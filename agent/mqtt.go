package main

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"log"
	"sync"
	"time"

	mqtt "github.com/eclipse/paho.mqtt.golang"
)

// mqttConn is a Conn over paho.mqtt.golang: MQTT 3.1.1 with mutual TLS
// on port 8883 (AWS has no device SDK for Go).
type mqttConn struct {
	c mqtt.Client

	mu        sync.Mutex
	connected bool                    // the first connect happened
	subs      map[string]func([]byte) // Subscribe's, renewed after a reconnect
}

// mqttDialer connects to AWS IoT, trusting only the given roots.
func mqttDialer(roots *x509.CertPool) DialFunc {
	return func(ctx context.Context, endpoint, clientID string, cert tls.Certificate) (Conn, error) {
		m := &mqttConn{subs: map[string]func([]byte){}}
		opts := mqtt.NewClientOptions().
			AddBroker("tls://" + endpoint + ":8883").
			SetClientID(clientID).
			SetTLSConfig(&tls.Config{
				Certificates: []tls.Certificate{cert},
				RootCAs:      roots,
				ServerName:   endpoint,
				MinVersion:   tls.VersionTLS12,
			}).
			SetCleanSession(true).
			SetKeepAlive(60 * time.Second).
			SetConnectTimeout(30 * time.Second).
			// The first connect fails with an error (Run retries); a
			// connection lost later is restored by paho
			SetConnectRetry(false).
			SetAutoReconnect(true).
			SetMaxReconnectInterval(5 * time.Minute).
			SetOnConnectHandler(m.onConnect)
		m.c = mqtt.NewClient(opts)
		if err := wait(ctx, m.c.Connect()); err != nil {
			return nil, err
		}
		return m, nil
	}
}

// onConnect runs after every connect. A clean session loses the
// subscriptions: after a reconnect, subscribe again and call each handler
// with nil, since a message may have been missed meanwhile.
func (m *mqttConn) onConnect(c mqtt.Client) {
	m.mu.Lock()
	first := !m.connected
	m.connected = true
	subs := make(map[string]func([]byte), len(m.subs))
	for t, h := range m.subs {
		subs[t] = h
	}
	m.mu.Unlock()
	if first {
		return
	}
	for topic, h := range subs {
		t := c.Subscribe(topic, 1, handler(h))
		if t.WaitTimeout(30*time.Second) && t.Error() == nil {
			h(nil)
		} else {
			log.Printf("subscribe %s again after the reconnect: %v", topic, t.Error())
		}
	}
}

func handler(h func([]byte)) mqtt.MessageHandler {
	return func(_ mqtt.Client, msg mqtt.Message) { h(msg.Payload()) }
}

// Subscribe calls h for every message on topic, and with nil after every
// reconnect.
func (m *mqttConn) Subscribe(ctx context.Context, topic string, h func([]byte)) error {
	m.mu.Lock()
	m.subs[topic] = h
	m.mu.Unlock()
	if err := wait(ctx, m.c.Subscribe(topic, 1, handler(h))); err != nil {
		return fmt.Errorf("subscribe %s: %w", topic, err)
	}
	return nil
}

func wait(ctx context.Context, t mqtt.Token) error {
	select {
	case <-t.Done():
		return t.Error()
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (m *mqttConn) IsConnected() bool { return m.c.IsConnectionOpen() }

func (m *mqttConn) Close() { m.c.Disconnect(250) }

// Request subscribes to the two answer topics first, then publishes.
func (m *mqttConn) Request(ctx context.Context, topic string, payload []byte) ([]byte, error) {
	type answer struct {
		accepted bool
		payload  []byte
	}
	answers := make(chan answer, 1)
	handler := func(accepted bool) mqtt.MessageHandler {
		return func(_ mqtt.Client, msg mqtt.Message) {
			select {
			case answers <- answer{accepted, msg.Payload()}:
			default:
			}
		}
	}
	accepted, rejected := topic+"/accepted", topic+"/rejected"
	for _, s := range []struct {
		topic    string
		accepted bool
	}{{accepted, true}, {rejected, false}} {
		if err := wait(ctx, m.c.Subscribe(s.topic, 1, handler(s.accepted))); err != nil {
			return nil, fmt.Errorf("subscribe %s: %w", s.topic, err)
		}
	}
	defer m.c.Unsubscribe(accepted, rejected)

	if err := wait(ctx, m.c.Publish(topic, 1, false, payload)); err != nil {
		return nil, fmt.Errorf("publish %s: %w", topic, err)
	}
	select {
	case a := <-answers:
		if !a.accepted {
			return nil, parseRejected(topic, a.payload)
		}
		return a.payload, nil
	case <-ctx.Done():
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			return nil, fmt.Errorf("%s: no answer", topic)
		}
		return nil, ctx.Err()
	}
}

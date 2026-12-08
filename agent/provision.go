package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"
)

// The fleet provisioning MQTT API of AWS IoT: a request is published to
// the topic, the answer comes on <topic>/accepted or <topic>/rejected.
// https://docs.aws.amazon.com/iot/latest/developerguide/fleet-provision-api.html
const csrTopic = "$aws/certificates/create-from-csr/json"

func provisionTopic(template string) string {
	return "$aws/provisioning-templates/" + template + "/provision/json"
}

// tokenMaxAge: AWS IoT accepts a certificate ownership token for one hour.
// Older than this, the agent asks for a new certificate instead of
// registering with the old one.
const tokenMaxAge = 55 * time.Minute

// Conn is an MQTT connection to AWS IoT (mqtt.go; a fake in the tests).
type Conn interface {
	// Request publishes payload to topic and returns the payload of the
	// reply on topic/accepted, or a *Rejected for topic/rejected.
	Request(ctx context.Context, topic string, payload []byte) ([]byte, error)
	// Subscribe calls h with the payload of every message on topic, and
	// with nil after every reconnect (a message may have been missed).
	Subscribe(ctx context.Context, topic string, h func(payload []byte)) error
	IsConnected() bool
	Close()
}

// Rejected is an answer on a /rejected topic.
type Rejected struct {
	Topic        string `json:"-"`
	StatusCode   int    `json:"statusCode"`
	ErrorCode    string `json:"errorCode"`
	ErrorMessage string `json:"errorMessage"`
}

func (r *Rejected) Error() string {
	return fmt.Sprintf("%s rejected (%d %s): %s", r.Topic, r.StatusCode, r.ErrorCode, r.ErrorMessage)
}

// tokenRejected: the ownership token is no longer valid; a new
// certificate is needed.
func (r *Rejected) tokenRejected() bool {
	return strings.Contains(strings.ToLower(r.ErrorCode+" "+r.ErrorMessage), "token")
}

func parseRejected(topic string, payload []byte) error {
	r := &Rejected{Topic: topic}
	if err := json.Unmarshal(payload, r); err != nil {
		r.ErrorMessage = string(payload)
	}
	return r
}

// issuedCert is the answer to CreateCertificateFromCsr: a certificate
// for the device's key, not active until RegisterThing.
type issuedCert struct {
	CertificateID  string    `json:"certificateId"`
	CertificatePEM string    `json:"certificatePem"`
	Token          string    `json:"certificateOwnershipToken"`
	Issued         time.Time `json:"-"`
}

// createCertificate sends the CSR (public key only) and returns the
// certificate AWS IoT signed.
func createCertificate(ctx context.Context, c Conn, csrPEM []byte, now time.Time) (*issuedCert, error) {
	req, _ := json.Marshal(map[string]string{"certificateSigningRequest": string(csrPEM)})
	reply, err := c.Request(ctx, csrTopic, req)
	if err != nil {
		return nil, err
	}
	var cert issuedCert
	if err := json.Unmarshal(reply, &cert); err != nil {
		return nil, fmt.Errorf("CreateCertificateFromCsr: %w", err)
	}
	if cert.CertificatePEM == "" || cert.Token == "" {
		return nil, errors.New("CreateCertificateFromCsr: the answer has no certificate or no ownership token")
	}
	cert.Issued = now
	return &cert, nil
}

// registerThing calls RegisterThing on the template with the serial
// number and returns the thing name AWS IoT registered.
func registerThing(ctx context.Context, c Conn, template, token, serial string) (string, error) {
	req, _ := json.Marshal(map[string]any{
		"certificateOwnershipToken": token,
		"parameters":                map[string]string{"SerialNumber": serial},
	})
	reply, err := c.Request(ctx, provisionTopic(template), req)
	if err != nil {
		return "", err
	}
	var ans struct {
		ThingName string `json:"thingName"`
	}
	if err := json.Unmarshal(reply, &ans); err != nil {
		return "", fmt.Errorf("RegisterThing: %w", err)
	}
	if ans.ThingName == "" {
		return "", errors.New("RegisterThing: the answer has no thing name")
	}
	return ans.ThingName, nil
}

module github.com/CloudConsultancies/demoOTA/agent

// The Go of Yocto scarthgap (1.22.x) builds the agent for the image, so the
// code and its dependencies may use only what Go 1.22 has. CI tests with
// this version too. paho.mqtt.golang stays at v1.5.0: v1.5.1 and later need
// Go 1.24.
go 1.22

require github.com/eclipse/paho.mqtt.golang v1.5.0

require (
	github.com/gorilla/websocket v1.5.3 // indirect
	golang.org/x/net v0.27.0 // indirect
	golang.org/x/sync v0.7.0 // indirect
)

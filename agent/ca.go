package main

import (
	"crypto/x509"
	_ "embed"
	"errors"
)

// The roots of AWS IoT's ATS endpoints (Amazon Trust Services), built
// into the agent so the image needs no CA bundle. From
// https://www.amazontrust.com/repository/ (SHA-256 fingerprints in
// docs/provisioning.md): Root CA 1 (RSA 2048) and Root CA 3 (EC P-256).
var (
	//go:embed ca/AmazonRootCA1.pem
	amazonRootCA1 []byte
	//go:embed ca/AmazonRootCA3.pem
	amazonRootCA3 []byte
)

func amazonRoots() (*x509.CertPool, error) {
	pool := x509.NewCertPool()
	for _, pem := range [][]byte{amazonRootCA1, amazonRootCA3} {
		if !pool.AppendCertsFromPEM(pem) {
			return nil, errors.New("an embedded Amazon root CA does not parse")
		}
	}
	return pool, nil
}

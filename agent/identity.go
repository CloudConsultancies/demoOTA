package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
)

// Identity is a provisioned device: its thing name, and its certificate
// with the key it was issued for.
type Identity struct {
	Thing string
	Cert  tls.Certificate
}

// loadIdentity returns nil, nil if the device has not provisioned yet
// (no certificate or no thing name). The thing file is written last, so
// its presence means a complete identity.
func loadIdentity(dir string) (*Identity, error) {
	thing, err := os.ReadFile(filepath.Join(dir, thingFile))
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	name := strings.TrimSpace(string(thing))
	if !strings.HasPrefix(name, thingPrefix) {
		return nil, fmt.Errorf("%s holds %q, not a demoOTA thing name", thingFile, name)
	}
	cert, err := tls.LoadX509KeyPair(filepath.Join(dir, deviceCrtFile), filepath.Join(dir, deviceKeyFile))
	if err != nil {
		return nil, fmt.Errorf("device certificate: %w", err)
	}
	return &Identity{Thing: name, Cert: cert}, nil
}

// loadOrCreateKey returns the device's private key, made on the device
// the first time: EC P-256, stored with mode 0600. The same key is kept
// for every attempt to provision; it is never sent anywhere (only the CSR
// with its public key is).
func loadOrCreateKey(dir string) (*ecdsa.PrivateKey, []byte, error) {
	path := filepath.Join(dir, deviceKeyFile)
	keyPEM, err := os.ReadFile(path)
	if err == nil {
		key, err := parseECKey(keyPEM)
		if err != nil {
			return nil, nil, fmt.Errorf("%s: %w", path, err)
		}
		return key, keyPEM, nil
	}
	if !errors.Is(err, fs.ErrNotExist) {
		return nil, nil, err
	}
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, nil, err
	}
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return nil, nil, err
	}
	keyPEM = pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
	if err := writeFileAtomic(path, keyPEM, 0o600); err != nil {
		return nil, nil, err
	}
	return key, keyPEM, nil
}

func parseECKey(keyPEM []byte) (*ecdsa.PrivateKey, error) {
	block, _ := pem.Decode(keyPEM)
	if block == nil {
		return nil, errors.New("no PEM block")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, err
	}
	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok || key.Curve != elliptic.P256() {
		return nil, errors.New("not an EC P-256 key")
	}
	return key, nil
}

// makeCSR is the certificate signing request for the key. AWS IoT takes
// only the public key from it; the subject names the thing for people.
func makeCSR(key *ecdsa.PrivateKey, commonName string) ([]byte, error) {
	der, err := x509.CreateCertificateRequest(rand.Reader, &x509.CertificateRequest{
		Subject: pkix.Name{Organization: []string{"demoOTA"}, CommonName: commonName},
	}, key)
	if err != nil {
		return nil, err
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE REQUEST", Bytes: der}), nil
}

// saveIdentity stores the certificate AWS IoT issued, after checking it
// belongs to the key, then the thing name (last: it marks the identity
// complete).
func saveIdentity(dir string, certPEM, keyPEM []byte, thing string) error {
	if _, err := tls.X509KeyPair(certPEM, keyPEM); err != nil {
		return fmt.Errorf("the issued certificate does not match the device key: %w", err)
	}
	if err := writeFileAtomic(filepath.Join(dir, deviceCrtFile), certPEM, 0o644); err != nil {
		return err
	}
	return writeFileAtomic(filepath.Join(dir, thingFile), []byte(thing+"\n"), 0o644)
}

// writeFileAtomic writes a temporary file next to path, syncs it and
// renames it: a power cut leaves the old file or the new one, never half.
func writeFileAtomic(path string, data []byte, mode fs.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if err := tmp.Chmod(mode); err != nil {
		tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Sync(); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmp.Name(), path); err != nil {
		return err
	}
	// The rename itself survives a power cut once the directory is synced
	if d, err := os.Open(dir); err == nil {
		d.Sync()
		d.Close()
	}
	return nil
}

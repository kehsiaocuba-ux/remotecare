package agent

import (
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"strings"
)

// Fingerprint returns SHA-256 of a DER certificate as "AB:CD:..." (same as the Python console).
func Fingerprint(der []byte) string {
	sum := sha256.Sum256(der)
	h := strings.ToUpper(hex.EncodeToString(sum[:]))
	parts := make([]string, 0, 32)
	for i := 0; i < len(h); i += 2 {
		parts = append(parts, h[i:i+2])
	}
	return strings.Join(parts, ":")
}

// NormalizeFingerprint keeps only hex digits and re-inserts colons.
func NormalizeFingerprint(fp string) string {
	var b strings.Builder
	for _, c := range strings.ToUpper(fp) {
		if (c >= '0' && c <= '9') || (c >= 'A' && c <= 'F') {
			b.WriteRune(c)
		}
	}
	h := b.String()
	parts := make([]string, 0, len(h)/2)
	for i := 0; i+1 < len(h); i += 2 {
		parts = append(parts, h[i:i+2])
	}
	return strings.Join(parts, ":")
}

// ErrPinMismatch is returned when the console certificate is not the pinned one.
var ErrPinMismatch = errors.New("console certificate fingerprint does not match the pinned one - " +
	"refusing to connect (possible man-in-the-middle or wrong console)")

// PinnedTLSConfig accepts exactly one certificate: the console's, identified by its fingerprint.
// No CA is trusted, so a network attacker cannot impersonate the console.
func PinnedTLSConfig(fingerprint, serverName string) *tls.Config {
	expected := NormalizeFingerprint(fingerprint)
	return &tls.Config{
		MinVersion:         tls.VersionTLS12,
		ServerName:         serverName,
		InsecureSkipVerify: true, // replaced by the pin check below
		VerifyPeerCertificate: func(raw [][]byte, _ [][]*x509.Certificate) error {
			if len(raw) == 0 {
				return errors.New("console sent no certificate")
			}
			got := Fingerprint(raw[0])
			if subtle.ConstantTimeCompare([]byte(got), []byte(expected)) != 1 {
				return fmt.Errorf("%w", ErrPinMismatch)
			}
			return nil
		},
	}
}

// AuthHMAC = hex(HMAC-SHA256(key, nonce + agentID)).
func AuthHMAC(key, nonce, agentID string) string {
	m := hmac.New(sha256.New, []byte(key))
	m.Write([]byte(nonce + agentID))
	return hex.EncodeToString(m.Sum(nil))
}

/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package onboarding

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

const (
	pathProvision = "/hook/provision"
	tierGold      = "gold"
	fieldTier     = "tier"
	operatorSAN   = "tlm-tenant-operator"
	hookHost      = "widget.tenant-acme.svc"
	tenantHost    = "acme.tenants.example.test"
)

// testCA signs server and client certificates for one test, the way platform-ca would.
type testCA struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
	pem  []byte
}

func newCA(t *testing.T) *testCA {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "test-ca"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	cert, _ := x509.ParseCertificate(der)
	return &testCA{cert: cert, key: key, pem: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})}
}

// issue returns PEM certificate and key for dnsName with the given usage.
func (ca *testCA) issue(t *testing.T, dnsName string, usage x509.ExtKeyUsage) ([]byte, []byte) {
	t.Helper()
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()), DNSNames: []string{dnsName},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{usage},
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, ca.cert, &key.PublicKey, ca.key)
	if err != nil {
		t.Fatal(err)
	}
	keyDER, err := x509.MarshalECPrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: keyDER})
}

func (ca *testCA) pool() *x509.CertPool {
	p := x509.NewCertPool()
	p.AddCert(ca.cert)
	return p
}

// certDir writes the operator's client identity and the platform root, as the kubelet mounts them.
func certDir(t *testing.T, ca *testCA) string {
	t.Helper()
	dir := t.TempDir()
	crt, key := ca.issue(t, operatorSAN, x509.ExtKeyUsageClientAuth)
	for name, data := range map[string][]byte{"tls.crt": crt, "tls.key": key, "ca.crt": ca.pem} {
		if err := os.WriteFile(filepath.Join(dir, name), data, 0o600); err != nil {
			t.Fatal(err)
		}
	}
	return dir
}

// server starts an HTTPS server with a certificate for serverName from ca.
func server(t *testing.T, ca *testCA, serverName string, clientAuth tls.ClientAuthType, h http.HandlerFunc) *httptest.Server {
	t.Helper()
	crt, key := ca.issue(t, serverName, x509.ExtKeyUsageServerAuth)
	pair, err := tls.X509KeyPair(crt, key)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewUnstartedServer(h)
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{pair}, ClientAuth: clientAuth, ClientCAs: ca.pool(), MinVersion: tls.VersionTLS12}
	srv.StartTLS()
	t.Cleanup(srv.Close)
	return srv
}

// client builds an HTTPClient whose every dial reaches srv.
func hookClient(t *testing.T, dir string, srv *httptest.Server, gateway string) *HTTPClient {
	t.Helper()
	addr := srv.Listener.Addr().String()
	c, _, err := NewHTTPClient(ClientConfig{
		CertDir: dir, GatewayAddress: gateway,
		Dial: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, addr)
		},
		SystemRoots: func() (*x509.CertPool, error) { return x509.NewCertPool(), nil },
	})
	if err != nil {
		t.Fatal(err)
	}
	return c
}

var widget = Target{Blueprint: "widget", Namespace: "tenant-acme", Path: pathProvision, Port: 8443}

func TestHTTPClientProvision(t *testing.T) {
	ca := newCA(t)
	var seen atomic.Pointer[http.Request]
	var body map[string]any
	srv := server(t, ca, hookHost, tls.RequireAndVerifyClientCert, func(w http.ResponseWriter, r *http.Request) {
		seen.Store(r)
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.WriteHeader(http.StatusCreated)
		_, _ = w.Write([]byte(`{"state":"pending","setupToken":"` + testToken + `","setupTokenExpiresAt":"` + testExpires + `"}`))
	})
	c := hookClient(t, certDir(t, ca), srv, "")
	resp, err := c.Provision(context.Background(), widget, ProvisionRequest{
		FirstName: "Jane", LastName: "Doe", Email: "admin@example.com", Fields: map[string]string{fieldTier: tierGold},
	}, "tlm-admin-uid")
	if err != nil {
		t.Fatal(err)
	}
	if resp.SetupToken != testToken || resp.State != StatePending {
		t.Errorf("response %+v", resp)
	}
	r := seen.Load()
	if r.Method != http.MethodPost || r.URL.Path != pathProvision || r.Header.Get(headerIdempotencyKey) != "tlm-admin-uid" ||
		r.Header.Get("Content-Type") != contentTypeJSON {
		t.Errorf("request %s %s, headers %v", r.Method, r.URL.Path, r.Header)
	}
	if r.TLS.ServerName != hookHost || len(r.TLS.PeerCertificates) == 0 || r.TLS.PeerCertificates[0].DNSNames[0] != operatorSAN {
		t.Errorf("TLS: server name %q, client certificate %v", r.TLS.ServerName, r.TLS.PeerCertificates)
	}
	if r.TLS.Version != tls.VersionTLS13 {
		t.Errorf("TLS version %x, want 1.3", r.TLS.Version)
	}
	want := map[string]any{"firstName": "Jane", "lastName": "Doe", "email": "admin@example.com", "reissueSetupToken": false, fieldTier: tierGold}
	if len(body) != len(want) {
		t.Fatalf("body %v", body)
	}
	for k, v := range want {
		if body[k] != v {
			t.Errorf("body[%s] = %v, want %v", k, body[k], v)
		}
	}
}

func TestHTTPClientTLSFailures(t *testing.T) {
	ca := newCA(t)
	ok := func(w http.ResponseWriter, _ *http.Request) { _, _ = w.Write([]byte(`{"state":"active"}`)) }
	t.Run("a server name outside the certificate fails", func(t *testing.T) {
		srv := server(t, ca, "gadget.tenant-acme.svc", tls.RequireAndVerifyClientCert, ok)
		_, err := hookClient(t, certDir(t, ca), srv, "").AdminStatus(context.Background(), widget, "k")
		if !errors.Is(err, ErrUnavailable) || !strings.Contains(err.Error(), "tls") {
			t.Fatalf("got %v, want a TLS failure", err)
		}
	})
	t.Run("a server from another CA fails", func(t *testing.T) {
		srv := server(t, newCA(t), hookHost, tls.NoClientCert, ok)
		_, err := hookClient(t, certDir(t, ca), srv, "").AdminStatus(context.Background(), widget, "k")
		if !errors.Is(err, ErrUnavailable) || !strings.Contains(err.Error(), "tls") {
			t.Fatalf("got %v, want a TLS failure", err)
		}
	})
	t.Run("a server that doesn't trust our client certificate refuses it", func(t *testing.T) {
		other := newCA(t)
		srv := server(t, ca, hookHost, tls.RequireAndVerifyClientCert, ok)
		srv.TLS.ClientCAs = other.pool()
		_, err := hookClient(t, certDir(t, ca), srv, "").AdminStatus(context.Background(), widget, "k")
		if !errors.Is(err, ErrUnavailable) {
			t.Fatalf("got %v, want unavailable", err)
		}
	})
	t.Run("errors never carry the URL", func(t *testing.T) {
		srv := server(t, newCA(t), hookHost, tls.NoClientCert, ok)
		_, err := hookClient(t, certDir(t, ca), srv, "").AdminStatus(context.Background(), widget, "tlm-admin-secretive")
		if strings.Contains(err.Error(), "secretive") || strings.Contains(err.Error(), hookHost) {
			t.Fatalf("error %q leaks the request", err)
		}
	})
}

func TestHTTPClientLimits(t *testing.T) {
	ca := newCA(t)
	t.Run("a response over 64 KiB is refused", func(t *testing.T) {
		srv := server(t, ca, hookHost, tls.RequireAndVerifyClientCert, func(w http.ResponseWriter, _ *http.Request) {
			_, _ = w.Write([]byte(`{"state":"active","pad":"` + strings.Repeat("x", maxResponseBytes) + `"}`))
		})
		_, err := hookClient(t, certDir(t, ca), srv, "").AdminStatus(context.Background(), widget, "k")
		if !errors.Is(err, ErrUnavailable) || !strings.Contains(err.Error(), "64 KiB") {
			t.Fatalf("got %v", err)
		}
	})
	t.Run("a slow hook times out", func(t *testing.T) {
		release := make(chan struct{})
		srv := server(t, ca, hookHost, tls.RequireAndVerifyClientCert, func(http.ResponseWriter, *http.Request) { <-release })
		// Cleanups run last-in first-out: release the handler before the server waits for it.
		t.Cleanup(func() { close(release) })
		ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
		defer cancel()
		_, err := hookClient(t, certDir(t, ca), srv, "").Invite(ctx, widget, InviteRequest{}, "k")
		if !errors.Is(err, ErrUnavailable) || !strings.Contains(err.Error(), "timeout") {
			t.Fatalf("got %v, want a timeout", err)
		}
	})
	t.Run("a redirect is not followed", func(t *testing.T) {
		var followed atomic.Bool
		srv := server(t, ca, hookHost, tls.RequireAndVerifyClientCert, func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path == "/elsewhere" {
				followed.Store(true)
			}
			http.Redirect(w, r, "/elsewhere", http.StatusFound)
		})
		_, err := hookClient(t, certDir(t, ca), srv, "").Invite(context.Background(), widget, InviteRequest{}, "k")
		if !errors.Is(err, ErrUnavailable) || followed.Load() {
			t.Fatalf("got %v, followed %v", err, followed.Load())
		}
	})
	t.Run("adminStatus sends the provision key as a query", func(t *testing.T) {
		var query, method string
		srv := server(t, ca, hookHost, tls.RequireAndVerifyClientCert, func(w http.ResponseWriter, r *http.Request) {
			query, method = r.URL.Query().Get("key"), r.Method
			_, _ = w.Write([]byte(`{"state":"pending"}`))
		})
		st, err := hookClient(t, certDir(t, ca), srv, "").AdminStatus(context.Background(), widget, "tlm-admin-uid")
		if err != nil || st != StatePending || query != "tlm-admin-uid" || method != http.MethodGet {
			t.Fatalf("state %q err %v query %q method %s", st, err, query, method)
		}
	})
}

func TestHTTPClientSmokeCheck(t *testing.T) {
	ca := newCA(t)
	var status atomic.Int32
	status.Store(http.StatusOK)
	var seen atomic.Pointer[http.Request]
	srv := server(t, ca, "*.tenants.example.test", tls.RequestClientCert, func(w http.ResponseWriter, r *http.Request) {
		seen.Store(r)
		w.WriteHeader(int(status.Load()))
	})
	c := hookClient(t, certDir(t, ca), srv, "gateway.example.test:443")
	if err := c.SmokeCheck(context.Background(), tenantHost, "/start"); err != nil {
		t.Fatal(err)
	}
	r := seen.Load()
	if r.Host != tenantHost || r.TLS.ServerName != tenantHost || r.URL.Path != "/start" || r.Method != http.MethodGet {
		t.Errorf("host %q, SNI %q, path %q", r.Host, r.TLS.ServerName, r.URL.Path)
	}
	if len(r.TLS.PeerCertificates) != 0 {
		t.Errorf("the smoke check presented a client certificate")
	}
	status.Store(http.StatusServiceUnavailable)
	err := c.SmokeCheck(context.Background(), tenantHost, "/start")
	if StatusOf(err) != http.StatusServiceUnavailable || !errors.Is(err, ErrUnavailable) {
		t.Errorf("got %v, want 503 unavailable", err)
	}
}

func TestNewHTTPClientNeedsTheFiles(t *testing.T) {
	if _, _, err := NewHTTPClient(ClientConfig{CertDir: t.TempDir()}); err == nil {
		t.Fatal("expected an error for an empty directory")
	}
	ca := newCA(t)
	dir := certDir(t, ca)
	if err := os.WriteFile(filepath.Join(dir, "ca.crt"), []byte("not PEM"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := NewHTTPClient(ClientConfig{CertDir: dir}); err == nil {
		t.Fatal("expected an error for a ca.crt without a certificate")
	}
}

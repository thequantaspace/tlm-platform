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
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sync/atomic"
	"time"

	"sigs.k8s.io/controller-runtime/pkg/certwatcher"
)

const (
	dialTimeout    = 3 * time.Second
	requestTimeout = 10 * time.Second
	// maxResponseBytes caps every response body we read.
	maxResponseBytes = 64 << 10

	headerIdempotencyKey = "Idempotency-Key"
	contentTypeJSON      = "application/json"
)

// ClientConfig configures the HTTP hook client.
type ClientConfig struct {
	// CertDir holds tls.crt and tls.key, the operator's client identity, and ca.crt, the platform
	// root that tenant Services and the Gateway certificate chain to.
	CertDir string
	// GatewayAddress is host:port of the shared Gateway's Service, dialled for every smoke check.
	// Empty dials <host>:443 through DNS.
	GatewayAddress string
	// Dial replaces the network dialer; tests use it to reach their servers.
	Dial func(ctx context.Context, network, addr string) (net.Conn, error)
	// SystemRoots replaces the system root pool; tests use it to trust nothing else.
	SystemRoots func() (*x509.CertPool, error)
}

// HTTPClient is the HookClient that speaks the onboarding contract over mutual TLS.
type HTTPClient struct {
	cfg     ClientConfig
	watcher *certwatcher.CertWatcher
	clients atomic.Pointer[clientPair]
}

type clientPair struct {
	hooks, smoke *http.Client
}

var _ HookClient = &HTTPClient{}

// NewHTTPClient loads the client identity and the platform root. The returned watcher must be
// started (it is a manager Runnable); on a renewal it reloads the key pair and the root.
func NewHTTPClient(cfg ClientConfig) (*HTTPClient, *certwatcher.CertWatcher, error) {
	if cfg.SystemRoots == nil {
		cfg.SystemRoots = x509.SystemCertPool
	}
	w, err := certwatcher.New(filepath.Join(cfg.CertDir, "tls.crt"), filepath.Join(cfg.CertDir, "tls.key"))
	if err != nil {
		return nil, nil, fmt.Errorf("loading the client certificate: %w", err)
	}
	c := &HTTPClient{cfg: cfg, watcher: w}
	if err := c.reload(); err != nil {
		return nil, nil, err
	}
	w.RegisterCallback(func(tls.Certificate) { _ = c.reload() })
	return c, w, nil
}

// reload rebuilds both HTTP clients with the current ca.crt. On an unreadable file it keeps the old ones.
func (c *HTTPClient) reload() error {
	caPEM, err := os.ReadFile(filepath.Join(c.cfg.CertDir, "ca.crt"))
	if err != nil {
		return fmt.Errorf("reading the platform root: %w", err)
	}
	platform := x509.NewCertPool()
	if !platform.AppendCertsFromPEM(caPEM) {
		return errors.New("the platform root ca.crt holds no PEM certificate")
	}
	smokeRoots, err := c.cfg.SystemRoots()
	if err != nil || smokeRoots == nil {
		smokeRoots = x509.NewCertPool()
	}
	smokeRoots.AppendCertsFromPEM(caPEM)

	hooksTLS := &tls.Config{
		MinVersion: tls.VersionTLS13,
		RootCAs:    platform,
		GetClientCertificate: func(*tls.CertificateRequestInfo) (*tls.Certificate, error) {
			return c.watcher.GetCertificate(nil)
		},
	}
	smokeTLS := &tls.Config{MinVersion: tls.VersionTLS12, RootCAs: smokeRoots}
	c.clients.Store(&clientPair{
		hooks: newHTTP(hooksTLS, c.dialer("")),
		smoke: newHTTP(smokeTLS, c.dialer(c.cfg.GatewayAddress)),
	})
	return nil
}

// dialer dials fixed when it is set, and the request's own address otherwise.
func (c *HTTPClient) dialer(fixed string) func(ctx context.Context, network, addr string) (net.Conn, error) {
	dial := c.cfg.Dial
	if dial == nil {
		dial = (&net.Dialer{Timeout: dialTimeout}).DialContext
	}
	return func(ctx context.Context, network, addr string) (net.Conn, error) {
		if fixed != "" {
			addr = fixed
		}
		ctx, cancel := context.WithTimeout(ctx, dialTimeout)
		defer cancel()
		return dial(ctx, network, addr)
	}
}

func newHTTP(tlsCfg *tls.Config, dial func(context.Context, string, string) (net.Conn, error)) *http.Client {
	return &http.Client{
		Timeout: requestTimeout,
		Transport: &http.Transport{
			TLSClientConfig:     tlsCfg,
			DialContext:         dial,
			TLSHandshakeTimeout: dialTimeout,
			ForceAttemptHTTP2:   false,
			MaxIdleConnsPerHost: 2,
			IdleConnTimeout:     90 * time.Second,
		},
		// The contract has no redirects; following one could send the body elsewhere.
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

// Provision calls provisionAdmin.
func (c *HTTPClient) Provision(ctx context.Context, t Target, req ProvisionRequest, key string) (ProvisionResponse, error) {
	body := map[string]any{}
	for k, v := range req.Fields {
		body[k] = v
	}
	body["firstName"], body["lastName"], body["email"] = req.FirstName, req.LastName, req.Email
	body["reissueSetupToken"] = req.Reissue

	status, resp, err := c.call(ctx, http.MethodPost, t.URL(nil), key, body)
	if err != nil {
		return ProvisionResponse{}, err
	}
	return parseProvision(status, resp)
}

// Invite calls inviteAdmin.
func (c *HTTPClient) Invite(ctx context.Context, t Target, req InviteRequest, key string) (InviteResponse, error) {
	body := map[string]any{
		"email": req.Email, "firstName": req.FirstName, "lastName": req.LastName,
		"tenantURL": req.TenantURL, "setupURL": req.SetupURL, "expiresAt": req.ExpiresAt,
	}
	status, resp, err := c.call(ctx, http.MethodPost, t.URL(nil), key, body)
	if err != nil {
		return InviteResponse{}, err
	}
	return parseInvite(status, resp)
}

// AdminStatus calls adminStatus with the provision idempotency key.
func (c *HTTPClient) AdminStatus(ctx context.Context, t Target, key string) (AdminState, error) {
	status, resp, err := c.call(ctx, http.MethodGet, t.URL(url.Values{"key": {key}}), "", nil)
	if err != nil {
		return "", err
	}
	return parseAdminStatus(status, resp)
}

// SmokeCheck sends GET https://<host><path> with SNI and Host set to host, and no client certificate.
func (c *HTTPClient) SmokeCheck(ctx context.Context, host, path string) error {
	u := url.URL{Scheme: schemeHTTPS, Host: host, Path: path}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u.String(), nil)
	if err != nil {
		return &RejectedError{Code: "invalid_url"}
	}
	resp, err := c.clients.Load().smoke.Do(req)
	if err != nil {
		return &UnavailableError{Class: transportClass(err)}
	}
	defer drain(resp.Body)
	if resp.StatusCode != http.StatusOK {
		return &UnavailableError{Status: resp.StatusCode, Class: fmt.Sprintf("returned %d", resp.StatusCode)}
	}
	return nil
}

// call sends one JSON request and returns the status and the body, at most 64 KiB.
func (c *HTTPClient) call(ctx context.Context, method, target, key string, body map[string]any) (int, []byte, error) {
	var reader io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			return 0, nil, &RejectedError{Code: "invalid_request"}
		}
		reader = bytes.NewReader(raw)
	}
	req, err := http.NewRequestWithContext(ctx, method, target, reader)
	if err != nil {
		return 0, nil, &RejectedError{Code: "invalid_url"}
	}
	req.Header.Set("Accept", contentTypeJSON)
	if body != nil {
		req.Header.Set("Content-Type", contentTypeJSON)
	}
	if key != "" {
		req.Header.Set(headerIdempotencyKey, key)
	}
	resp, err := c.clients.Load().hooks.Do(req)
	if err != nil {
		return 0, nil, &UnavailableError{Class: transportClass(err)}
	}
	defer drain(resp.Body)
	raw, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes+1))
	switch {
	case err != nil:
		return 0, nil, &UnavailableError{Status: resp.StatusCode, Class: "reading the response: " + transportClass(err)}
	case len(raw) > maxResponseBytes:
		return 0, nil, &UnavailableError{Status: resp.StatusCode, Class: "response larger than 64 KiB"}
	}
	return resp.StatusCode, raw, nil
}

func drain(body io.ReadCloser) {
	_, _ = io.Copy(io.Discard, io.LimitReader(body, maxResponseBytes))
	_ = body.Close()
}

// transportClass names a transport failure without its URL, which url.Error would print.
func transportClass(err error) string {
	var netErr net.Error
	var certErr *tls.CertificateVerificationError
	var hostErr x509.HostnameError
	var unknownAuth x509.UnknownAuthorityError
	var opErr *net.OpError
	switch {
	case errors.Is(err, context.DeadlineExceeded), errors.As(err, &netErr) && netErr.Timeout():
		return "timeout"
	case errors.Is(err, context.Canceled):
		return "canceled"
	case errors.As(err, &certErr), errors.As(err, &hostErr), errors.As(err, &unknownAuth):
		return "tls: server certificate not trusted"
	case errors.As(err, &opErr) && opErr.Op == "dial":
		return "dial failed"
	case errors.As(err, &opErr) && opErr.Op == "remote error":
		return "tls: handshake refused"
	}
	return "request failed"
}

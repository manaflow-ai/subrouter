package main

import (
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/websocket"
)

func TestPublicTLSListenerKeepsTheSocketPeerForHTTPSAndWebSocket(t *testing.T) {
	fixture := httptest.NewTLSServer(nil)
	defer fixture.Close()
	cert := fixture.TLS.Certificates[0]
	key, err := x509.MarshalPKCS8PrivateKey(cert.PrivateKey)
	if err != nil {
		t.Fatal(err)
	}
	dir := t.TempDir()
	certFile := filepath.Join(dir, "cert.pem")
	keyFile := filepath.Join(dir, "key.pem")
	for path, block := range map[string]pem.Block{
		certFile: {Type: "CERTIFICATE", Bytes: cert.Certificate[0]},
		keyFile:  {Type: "PRIVATE KEY", Bytes: key},
	} {
		if err := os.WriteFile(path, pem.EncodeToMemory(&block), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	config, err := loadPublicTLSConfig(certFile, keyFile)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := loadPublicTLSConfig(certFile, ""); err == nil {
		t.Fatal("accepted a certificate without a key")
	}
	if _, err := loadPublicTLSConfig(certFile, certFile); err == nil {
		t.Fatal("accepted invalid key material")
	}
	if config, err := loadPublicTLSConfig("", ""); config != nil || err != nil {
		t.Fatalf("default TCP listener configuration = %v, %v", config, err)
	}

	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	server := &http.Server{
		TLSConfig: config,
		Protocols: publicListenerProtocols(config),
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			host, _, err := net.SplitHostPort(r.RemoteAddr)
			if err != nil || r.TLS == nil {
				http.Error(w, "expected a direct TLS peer", http.StatusBadRequest)
				return
			}
			if !websocket.IsWebSocketUpgrade(r) {
				_, _ = io.WriteString(w, host)
				return
			}
			upgrader := websocket.Upgrader{}
			conn, err := upgrader.Upgrade(w, r, nil)
			if err != nil {
				return
			}
			defer conn.Close()
			_ = conn.WriteMessage(websocket.TextMessage, []byte(host))
		}),
	}
	done := make(chan error, 1)
	go func() { done <- servePublicListener(server, listener) }()
	t.Cleanup(func() {
		_ = server.Close()
		if err := <-done; !errors.Is(err, http.ErrServerClosed) {
			t.Errorf("serve public listener: %v", err)
		}
	})

	roots := x509.NewCertPool()
	roots.AddCert(fixture.Certificate())
	clientTLS := &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12}
	client := &http.Client{Timeout: 5 * time.Second, Transport: &http.Transport{TLSClientConfig: clientTLS, ForceAttemptHTTP2: true}}
	defer client.CloseIdleConnections()

	httpsURL := "https://" + listener.Addr().String()
	httpsRequest, err := http.NewRequestWithContext(t.Context(), http.MethodGet, httpsURL, nil)
	if err != nil {
		t.Fatal(err)
	}
	httpsRequest.Header.Set("X-Forwarded-For", "203.0.113.1")
	response, err := client.Do(httpsRequest)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.TLS == nil || response.TLS.NegotiatedProtocol != "http/1.1" || response.ProtoMajor != 1 {
		t.Fatalf("expected HTTP/1.1, negotiated %s", response.Proto)
	}
	body, err := io.ReadAll(response.Body)
	if err != nil || response.StatusCode != http.StatusOK || string(body) != "127.0.0.1" {
		t.Fatalf("HTTPS peer = %q, HTTP %d, %v", body, response.StatusCode, err)
	}

	dialer := &websocket.Dialer{TLSClientConfig: clientTLS, HandshakeTimeout: 5 * time.Second}
	conn, _, err := dialer.DialContext(t.Context(), "wss"+strings.TrimPrefix(httpsURL, "https"), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	_, peer, err := conn.ReadMessage()
	if err != nil || string(peer) != "127.0.0.1" {
		t.Fatalf("WebSocket peer = %q, %v", peer, err)
	}
}

func TestServeRejectsDirectTLSOnSupervisedWorker(t *testing.T) {
	t.Setenv(inheritedListenerFDEnv, "3")
	if err := serve([]string{"--tls-cert-file", "cert.pem", "--tls-key-file", "key.pem"}); err == nil ||
		!strings.Contains(err.Error(), "supervised worker") {
		t.Fatalf("serve with an inherited worker socket returned %v", err)
	}
}

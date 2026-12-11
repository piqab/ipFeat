package engine

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"io"
	"net"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
)

func TestSSHProbeAndChangedKeyNeverSendPassword(t *testing.T) {
	var passwords atomic.Int32
	dial, fingerprint := fakeProvisioningSSH(t, &passwords, nil)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	found, err := ProbeServerSSH(ctx, "192.0.2.1", 22, dial)
	if err != nil || found != fingerprint {
		t.Fatalf("probe got %q, %v", found, err)
	}
	_, _, err = connectServerSSH(ctx, "192.0.2.1", 22, serverPasswordSSH("test password", fingerprint+"changed"), dial)
	if err == nil || !strings.Contains(err.Error(), "does not match") {
		t.Fatalf("changed key returned %v", err)
	}
	if got := passwords.Load(); got != 0 {
		t.Fatalf("sent %d passwords on an untrusted connection", got)
	}
}

func TestRemoveServerUsesOnlySelectedInstance(t *testing.T) {
	const instance = "0123456789abcdef01234567"
	var passwords atomic.Int32
	scripts := make(chan string, 1)
	dial, fingerprint := fakeProvisioningSSH(t, &passwords, scripts)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	access := ServerRemovalRequest{Host: "192.0.2.1", SSHPort: 22, Fingerprint: fingerprint, Password: "test password",
		Instance: instance + "/../other-instance"}
	if err := removeServer(ctx, access, dial); err == nil {
		t.Fatal("accepted an invalid instance")
	}
	if passwords.Load() != 0 {
		t.Fatal("invalid instance authenticated")
	}
	access.Instance = instance
	if err := removeServer(ctx, access, dial); err != nil {
		t.Fatal(err)
	}
	script := <-scripts
	for _, expected := range []string{
		"directory=/etc/ipfeat-server/" + instance, "name=ipfeat-server-" + instance + ".service",
		"ExecStart=/etc/ipfeat-server/" + instance + "/ipfeat-server",
	} {
		if !strings.Contains(script, expected) {
			t.Fatalf("missing %q in removal script", expected)
		}
	}
	if strings.Contains(script, "@INSTANCE@") || strings.Contains(script, "@UNIT@") {
		t.Fatal("unexpanded removal template")
	}
}

func fakeProvisioningSSH(t *testing.T, passwords *atomic.Int32, scripts chan<- string) (
	func(context.Context, string, string) (net.Conn, error), string,
) {
	t.Helper()
	_, key, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(key)
	if err != nil {
		t.Fatal(err)
	}
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = listener.Close() })
	config := &ssh.ServerConfig{PasswordCallback: func(connection ssh.ConnMetadata, password []byte) (*ssh.Permissions, error) {
		passwords.Add(1)
		if connection.User() != "root" || string(password) != "test password" {
			return nil, errors.New("unexpected credentials")
		}
		return nil, nil
	}}
	config.AddHostKey(signer)
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go serveProvisioningSSH(conn, config, scripts)
		}
	}()
	dial := func(ctx context.Context, _, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, "tcp4", listener.Addr().String())
	}
	return dial, ssh.FingerprintSHA256(signer.PublicKey())
}

func serveProvisioningSSH(conn net.Conn, config *ssh.ServerConfig, scripts chan<- string) {
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
	_, channels, global, err := ssh.NewServerConn(conn, config)
	if err != nil {
		return
	}
	go ssh.DiscardRequests(global)
	for request := range channels {
		if scripts == nil || request.ChannelType() != "session" {
			_ = request.Reject(ssh.UnknownChannelType, "unexpected channel")
			continue
		}
		channel, requests, err := request.Accept()
		if err != nil {
			return
		}
		for command := range requests {
			var payload struct{ Command string }
			ok := command.Type == "exec" && ssh.Unmarshal(command.Payload, &payload) == nil && payload.Command == "/bin/bash -s"
			_ = command.Reply(ok, nil)
			if !ok {
				continue
			}
			script, _ := io.ReadAll(channel)
			scripts <- string(script)
			_, _ = io.WriteString(channel, "\nIPFEAT_REMOVE_OK\n")
			_, _ = channel.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{}))
			_ = channel.Close()
			return
		}
	}
}

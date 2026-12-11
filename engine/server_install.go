package engine

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/subtle"
	_ "embed"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
	"strings"
	"time"

	"github.com/piqab/ipFeat/engine/server"

	"golang.org/x/crypto/ssh"
)

//go:embed ipfeat_server_install.sh
var ipfeatServerInstaller string

//go:embed ipfeat_server_remove.sh
var ipfeatServerRemover string

//go:embed ipfeat_server.service
var ipfeatServerUnit string

func serverUnit(instance string) string {
	return strings.ReplaceAll(strings.TrimSuffix(ipfeatServerUnit, "\n"), "@INSTANCE@", instance)
}

type ServerInstallRequest struct {
	Protocol    string `json:"protocol"`
	Host        string `json:"host"`
	SSHPort     int    `json:"ssh_port"`
	ServicePort int    `json:"service_port"`
	Fingerprint string `json:"fingerprint"`
	Password    string `json:"password"`
}

func (r ServerInstallRequest) validate() error {
	if r.ServicePort < 1 || r.ServicePort > 65535 || (r.Protocol != "hysteria2" && r.SSHPort == r.ServicePort) {
		return errors.New("A valid service port is required")
	}
	return validateServerSSH(r.Host, r.SSHPort, r.Password, r.Fingerprint)
}

func validateSSHEndpoint(host string, port int) error {
	ip, err := netip.ParseAddr(host)
	if err != nil || !ip.Is4() || !ip.IsGlobalUnicast() || port < 1 || port > 65535 {
		return errors.New("A valid IPv4 address and SSH port are required")
	}
	return nil
}

func validateServerSSH(host string, port int, password, trusted string) error {
	if err := validateSSHEndpoint(host, port); err != nil {
		return err
	}
	if password == "" || len(password) > 1024 {
		return errors.New("The root SSH password is required")
	}
	fingerprint, ok := strings.CutPrefix(trusted, "SHA256:")
	hash, err := base64.RawStdEncoding.DecodeString(fingerprint)
	if !ok || err != nil || len(hash) != 32 {
		return errors.New("The trusted SSH host key fingerprint must be in SHA256 format")
	}
	return nil
}

type ServerRemovalRequest struct {
	Host        string `json:"host"`
	SSHPort     int    `json:"ssh_port"`
	Fingerprint string `json:"fingerprint"`
	Password    string `json:"password"`
	Instance    string `json:"instance"`
}

type ServerInstallResult struct {
	Instance string          `json:"instance"`
	Arch     string          `json:"arch"`
	Outbound json.RawMessage `json:"outbound"`
}

func AndroidInstallServer(ctx context.Context, access ServerInstallRequest, activation AndroidActivation,
	assets func(string) ([]byte, error), dial func(context.Context, string, string) (net.Conn, error)) (ServerInstallResult, error) {
	expires := AndroidActivationExpiration(activation)
	if expires == 0 {
		return ServerInstallResult{}, errors.New("Android activation required")
	}
	ctx, cancel := context.WithDeadline(ctx, time.Unix(expires, 0))
	defer cancel()
	return InstallServer(ctx, access, assets, dial)
}

func InstallServer(ctx context.Context, access ServerInstallRequest, assets func(string) ([]byte, error),
	dial func(context.Context, string, string) (net.Conn, error)) (ServerInstallResult, error) {
	var result ServerInstallResult
	if err := access.validate(); err != nil {
		return result, err
	}
	profile, err := server.NewProfile(access.Protocol, access.Host, access.ServicePort)
	if err != nil {
		return result, err
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	client, closeClient, err := connectServerSSH(ctx, access.Host, access.SSHPort,
		serverPasswordSSH(access.Password, access.Fingerprint), dial)
	if err != nil {
		return result, err
	}
	defer closeClient()
	probe, err := client.NewSession()
	if err != nil {
		return result, err
	}
	var platform limitedSSHOutput
	probe.Stdout = &platform
	probeErr := probe.Run("uname -m")
	_ = probe.Close()
	if probeErr != nil {
		return result, fmt.Errorf("SSH platform check: %w", probeErr)
	}
	switch strings.TrimSpace(platform.String()) {
	case "x86_64":
		result.Arch = "amd64"
	case "aarch64", "arm64":
		result.Arch = "arm64"
	default:
		return result, errors.New("Unsupported server architecture")
	}
	binary, err := assets(result.Arch)
	if err != nil {
		return result, err
	}
	if len(binary) == 0 || len(binary) > 32<<20 {
		return result, errors.New("Invalid packaged ipFeat server binary")
	}
	digest := sha256.Sum256(binary)
	template := strings.NewReplacer(
		"@INSTANCE@", profile.ID, "@UNIT@", serverUnit(profile.ID),
		"@ARCH@", result.Arch, "@DIGEST@", fmt.Sprintf("%x", digest),
		"@CONFIG@", base64.StdEncoding.EncodeToString(profile.Config),
	).Replace(ipfeatServerInstaller)
	prefix, suffix, ok := strings.Cut(template, "@BINARY@")
	if !ok {
		return result, errors.New("Invalid embedded install script")
	}
	session, err := client.NewSession()
	if err != nil {
		return result, err
	}
	defer session.Close()
	session.Stdin = io.MultiReader(strings.NewReader(prefix), serverArchiveForShell(binary), strings.NewReader(suffix))

	var output limitedSSHOutput
	session.Stdout, session.Stderr = &output, io.Discard
	commandErr := session.Run("/bin/bash -s")
	if commandErr != nil || !strings.Contains(output.String(), "\nIPFEAT_INSTALL_OK\n") {
		switch {
		case ctx.Err() != nil:
			return result, errors.New("SSH installation timed out or activation expired")
		case strings.Contains(output.String(), "\nIPFEAT_EXISTS\n"):
			return result, errors.New("An instance with the same ID exists; installation stopped")
		case strings.Contains(output.String(), "\nIPFEAT_START_FAILED\n"):
			return result, errors.New("The instance could not start. Check whether the selected TCP or UDP port is occupied.")
		case strings.Contains(output.String(), "\nIPFEAT_UNSUPPORTED\n"):
			return result, errors.New("This installer requires Debian or Ubuntu with systemd on amd64 or arm64")
		default:
			return result, errors.New("Server installation did not complete. Check systemd and the service port.")
		}
	}
	result.Instance, result.Outbound = profile.ID, profile.Outbound
	return result, nil
}

// ProbeServerSSH stops during host-key verification, before any SSH authentication.
func ProbeServerSSH(ctx context.Context, host string, port int, dial func(context.Context, string, string) (net.Conn, error)) (string, error) {
	if err := validateSSHEndpoint(host, port); err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	var fingerprint string
	_, closeClient, err := connectServerSSH(ctx, host, port, &ssh.ClientConfig{
		User: "root",
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			fingerprint = ssh.FingerprintSHA256(key)
			return errors.New("SSH host key confirmation required")
		},
	}, dial)
	if closeClient != nil {
		closeClient()
	}
	if fingerprint == "" {
		return "", err
	}
	return fingerprint, nil
}

func RemoveAndroidServer(ctx context.Context, access ServerRemovalRequest, activation AndroidActivation,
	dial func(context.Context, string, string) (net.Conn, error)) error {
	expires := AndroidActivationExpiration(activation)
	if expires == 0 {
		return errors.New("Android activation required")
	}
	ctx, cancel := context.WithDeadline(ctx, time.Unix(expires, 0))
	defer cancel()
	return removeServer(ctx, access, dial)
}

func removeServer(ctx context.Context, access ServerRemovalRequest, dial func(context.Context, string, string) (net.Conn, error)) error {
	id, err := hex.DecodeString(access.Instance)
	if err != nil || len(id) != 12 || hex.EncodeToString(id) != access.Instance {
		return errors.New("Invalid ipFeat server instance")
	}
	if err := validateServerSSH(access.Host, access.SSHPort, access.Password, access.Fingerprint); err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	client, closeClient, err := connectServerSSH(ctx, access.Host, access.SSHPort,
		serverPasswordSSH(access.Password, access.Fingerprint), dial)
	if err != nil {
		return err
	}
	defer closeClient()
	session, err := client.NewSession()
	if err != nil {
		return err
	}
	defer session.Close()
	session.Stdin = strings.NewReader(strings.NewReplacer("@INSTANCE@", access.Instance, "@UNIT@", serverUnit(access.Instance)).Replace(ipfeatServerRemover))
	var output limitedSSHOutput
	session.Stdout, session.Stderr = &output, io.Discard
	err = session.Run("/bin/bash -s")
	switch {
	case err == nil && strings.Contains(output.String(), "\nIPFEAT_REMOVE_OK\n"):
		return nil
	case ctx.Err() != nil:
		return fmt.Errorf("SSH removal interrupted: %w", ctx.Err())
	case strings.Contains(output.String(), "\nIPFEAT_REMOVE_REFUSED\n"):
		return errors.New("The server files do not match this ipFeat instance. Nothing was removed.")
	default:
		return errors.New("The VPS did not confirm removal of the ipFeat instance")
	}
}

func serverPasswordSSH(password, fingerprint string) *ssh.ClientConfig {
	return &ssh.ClientConfig{
		User: "root",
		Auth: []ssh.AuthMethod{ssh.Password(password)},
		HostKeyCallback: func(_ string, _ net.Addr, key ssh.PublicKey) error {
			if subtle.ConstantTimeCompare([]byte(ssh.FingerprintSHA256(key)), []byte(fingerprint)) != 1 {
				return errors.New("SSH host key does not match the trusted fingerprint")
			}
			return nil
		},
	}
}

func connectServerSSH(ctx context.Context, host string, port int, config *ssh.ClientConfig,
	dial func(context.Context, string, string) (net.Conn, error)) (*ssh.Client, func(), error) {
	target := net.JoinHostPort(host, strconv.Itoa(port))
	conn, err := dial(ctx, "tcp4", target)
	if err != nil {
		return nil, nil, fmt.Errorf("SSH connection: %w", err)
	}
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	closeConn := func() {
		stop()
		_ = conn.Close()
	}
	if err := conn.SetDeadline(time.Now().Add(20 * time.Second)); err != nil {
		closeConn()
		return nil, nil, err
	}
	transport, channels, requests, err := ssh.NewClientConn(conn, target, config)
	if err != nil {
		closeConn()
		return nil, nil, fmt.Errorf("SSH handshake: %w", err)
	}
	client := ssh.NewClient(transport, channels, requests)
	closeClient := func() {
		closeConn()
		_ = client.Close()
	}
	if err := conn.SetDeadline(time.Time{}); err != nil {
		closeClient()
		return nil, nil, err
	}
	return client, closeClient, nil
}

func serverArchiveForShell(binary []byte) io.Reader {
	// 57 bytes encode to a 76-character base64 line.
	const block = 57
	var payload bytes.Buffer
	encoded := make([]byte, 76)
	for len(binary) > 0 {
		n := min(len(binary), block)
		base64.StdEncoding.Encode(encoded, binary[:n])
		payload.Write(encoded[:base64.StdEncoding.EncodedLen(n)])
		payload.WriteByte('\n')
		binary = binary[n:]
	}
	return &payload
}

type limitedSSHOutput struct{ buffer bytes.Buffer }

func (w *limitedSSHOutput) String() string { return w.buffer.String() }

func (w *limitedSSHOutput) Write(p []byte) (int, error) {
	const capacity = 8192
	if len(p) >= capacity {
		w.buffer.Reset()
		_, _ = w.buffer.Write(p[len(p)-capacity:])
		return len(p), nil
	}
	if excess := w.buffer.Len() + len(p) - capacity; excess > 0 {
		w.buffer.Next(excess)
	}
	_, _ = w.buffer.Write(p)
	return len(p), nil
}

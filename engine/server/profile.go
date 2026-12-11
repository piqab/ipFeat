package server

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"math/big"
	"net"
	"net/netip"
	"time"

	"github.com/google/uuid"
)

const Version = "1"

type Config struct {
	Version string          `json:"version"`
	Inbound json.RawMessage `json:"inbound"`
}

type Profile struct {
	ID       string
	Config   []byte
	Outbound json.RawMessage
}

func NewProfile(protocol, host string, port int) (Profile, error) {
	var result Profile
	ip, err := netip.ParseAddr(host)
	if err != nil || !ip.Is4() || !ip.IsGlobalUnicast() || port < 1 || port > 65535 {
		return result, errors.New("Invalid server IPv4 address or port")
	}
	id := make([]byte, 12)
	if _, err := rand.Read(id); err != nil {
		return result, err
	}
	result.ID = hex.EncodeToString(id)
	in := map[string]any{"type": protocol, "tag": "server-in", "listen": "0.0.0.0", "listen_port": port}
	out := map[string]any{"type": protocol, "tag": "ipfeat-" + result.ID, "server": host, "server_port": port}
	addUser := func(key, value string) {
		in["users"] = []map[string]string{{"name": "ipfeat", key: value}}
		out[key] = value
	}
	switch protocol {
	case "shadowsocks":
		key := make([]byte, 16)
		if _, err := rand.Read(key); err != nil {
			return result, err
		}
		password := base64.StdEncoding.EncodeToString(key)
		in["method"], in["password"] = "2022-blake3-aes-128-gcm", password
		out["method"], out["password"] = in["method"], password
	case "vmess", "vless":
		id, err := uuid.NewRandom()
		if err != nil {
			return result, err
		}
		addUser("uuid", id.String())
		if protocol == "vmess" {
			out["security"] = "auto"
		}
	case "trojan", "hysteria2", "anytls":
		secret := make([]byte, 32)
		if _, err := rand.Read(secret); err != nil {
			return result, err
		}
		addUser("password", base64.RawURLEncoding.EncodeToString(secret))
	default:
		return result, errors.New("Unsupported ipFeat server protocol")
	}
	if protocol != "shadowsocks" {
		cert, key, err := certificate(ip)
		if err != nil {
			return result, err
		}
		in["tls"] = map[string]any{"enabled": true, "certificate": []string{cert}, "key": []string{key}}
		out["tls"] = map[string]any{"enabled": true, "server_name": host, "certificate": []string{cert}}
	}
	inbound, err := json.Marshal(in)
	if err != nil {
		return result, err
	}
	result.Config, err = json.Marshal(Config{Version: Version, Inbound: inbound})
	if err != nil {
		return result, err
	}
	result.Outbound, err = json.Marshal(out)
	return result, err
}

func certificate(ip netip.Addr) (string, string, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return "", "", err
	}
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 128))
	if err != nil {
		return "", "", err
	}
	serial.Add(serial, big.NewInt(1))
	now := time.Now()
	cert := &x509.Certificate{
		SerialNumber: serial, NotBefore: now.Add(-time.Hour), NotAfter: now.AddDate(2, 0, 0),
		IPAddresses:           []net.IP{net.IP(ip.AsSlice())},
		BasicConstraintsValid: true,
		KeyUsage:              x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, cert, cert, &key.PublicKey, key)
	if err != nil {
		return "", "", err
	}
	private, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		return "", "", err
	}
	return string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})),
		string(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: private})), nil
}

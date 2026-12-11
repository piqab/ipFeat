package engine

import (
	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/x509"
	_ "embed"
	"encoding/base64"
	"encoding/json"
	"strings"
	"time"
)

//go:embed android_activation_public.txt
var androidIssuerPublic string

type AndroidActivation struct {
	Token  string `json:"token"`
	Public string `json:"public"`
	Proof  string `json:"proof"`
}

type androidActivationClaims struct {
	Version int    `json:"v"`
	Device  string `json:"device"`
	Nonce   string `json:"nonce"`
	Issued  int64  `json:"iat"`
	Expires int64  `json:"exp"`
	Scope   string `json:"scope"`
}

func AndroidActivationExpiration(activation AndroidActivation) int64 {
	issuer, err := base64.StdEncoding.DecodeString(strings.TrimSpace(androidIssuerPublic))
	if err != nil {
		return 0
	}
	return verifyAndroidActivation(activation, issuer, time.Now())
}

func verifyAndroidActivation(activation AndroidActivation, issuer []byte, now time.Time) int64 {
	payload64, signature64, ok := strings.Cut(activation.Token, ".")
	if !ok || len(activation.Token) > 2048 || len(activation.Public) > 256 || len(activation.Proof) > 256 {
		return 0
	}
	payload, err1 := base64.RawURLEncoding.DecodeString(payload64)
	signature, err2 := base64.RawURLEncoding.DecodeString(signature64)
	device, err3 := base64.RawURLEncoding.DecodeString(activation.Public)
	proof, err4 := base64.RawURLEncoding.DecodeString(activation.Proof)
	if err1 != nil || err2 != nil || err3 != nil || err4 != nil {
		return 0
	}
	issuerKey, err := parseAndroidActivationKey(issuer)
	if err != nil {
		return 0
	}
	sum := sha256.Sum256(payload)
	if !ecdsa.VerifyASN1(issuerKey, sum[:], signature) {
		return 0
	}
	var claims androidActivationClaims
	if json.Unmarshal(payload, &claims) != nil || claims.Version != 1 || claims.Scope != "android-pro" ||
		claims.Expires <= now.Unix() || claims.Issued > now.Add(2*time.Minute).Unix() ||
		claims.Issued <= 0 || claims.Expires <= claims.Issued || claims.Expires-claims.Issued > 366*24*3600 {
		return 0
	}
	nonce, err := base64.RawURLEncoding.DecodeString(claims.Nonce)
	if err != nil || len(nonce) != 16 {
		return 0
	}
	deviceID := sha256.Sum256(device)
	if claims.Device != base64.RawURLEncoding.EncodeToString(deviceID[:]) {
		return 0
	}
	deviceKey, err := parseAndroidActivationKey(device)
	if err != nil {
		return 0
	}
	proofHash := sha256.Sum256([]byte("ipfeat-android-proof-v1:" + activation.Token))
	if !ecdsa.VerifyASN1(deviceKey, proofHash[:], proof) {
		return 0
	}
	return claims.Expires
}

func parseAndroidActivationKey(der []byte) (*ecdsa.PublicKey, error) {
	public, err := x509.ParsePKIXPublicKey(der)
	if err != nil {
		return nil, err
	}
	key, ok := public.(*ecdsa.PublicKey)
	if !ok || key.Params().Name != "P-256" {
		return nil, x509.ErrUnsupportedAlgorithm
	}
	return key, nil
}

func androidBasicRoute(route string) string {
	if route == "" || route == "direct" || route == "reject" {
		return route
	}
	return "reject"
}

func (r *androidRules) restrictToBasic() {
	r.Default = androidBasicRoute(r.Default)
	for name, app := range r.Apps {
		app.Route = androidBasicRoute(app.Route)
		r.Apps[name] = app
	}
	for name, route := range r.Groups {
		r.Groups[name] = androidBasicRoute(route)
	}
	for ip, route := range r.IPs {
		r.IPs[ip] = androidBasicRoute(route)
	}
}

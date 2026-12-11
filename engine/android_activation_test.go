package engine

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"testing"
	"time"
)

func TestAndroidActivationIsBoundToTheDeviceKeyAndExpiry(t *testing.T) {
	issuer, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	device, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	foreign, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	issuerDER, _ := x509.MarshalPKIXPublicKey(&issuer.PublicKey)
	deviceDER, _ := x509.MarshalPKIXPublicKey(&device.PublicKey)
	encode := base64.RawURLEncoding.EncodeToString
	identifier := sha256.Sum256(deviceDER)
	now := time.Now()
	claims := androidActivationClaims{
		Version: 1, Scope: "android-pro", Device: encode(identifier[:]), Nonce: encode(make([]byte, 16)),
		Issued: now.Unix(), Expires: now.Add(time.Hour).Unix(),
	}
	body, _ := json.Marshal(claims)
	hash := sha256.Sum256(body)
	signature, _ := ecdsa.SignASN1(rand.Reader, issuer, hash[:])
	token := encode(body) + "." + encode(signature)
	proofHash := sha256.Sum256([]byte("ipfeat-android-proof-v1:" + token))
	proof, _ := ecdsa.SignASN1(rand.Reader, device, proofHash[:])
	got := AndroidActivation{Token: token, Public: encode(deviceDER), Proof: encode(proof)}
	if expires := verifyAndroidActivation(got, issuerDER, now); expires != claims.Expires {
		t.Fatalf("valid activation expired at %d, want %d", expires, claims.Expires)
	}
	if verifyAndroidActivation(got, issuerDER, now.Add(time.Hour)) != 0 {
		t.Fatal("accepted expired activation")
	}
	otherProof, _ := ecdsa.SignASN1(rand.Reader, foreign, proofHash[:])
	got.Proof = encode(otherProof)
	if verifyAndroidActivation(got, issuerDER, now) != 0 {
		t.Fatal("accepted proof signed by a different device")
	}
	wrongIssuer, _ := x509.MarshalPKIXPublicKey(&foreign.PublicKey)
	got.Proof = encode(proof)
	if verifyAndroidActivation(got, wrongIssuer, now) != 0 {
		t.Fatal("accepted a response signed by an untrusted issuer")
	}
}

func TestUnactivatedAndroidRulesDoNotFallBackFromAGatewayToDirect(t *testing.T) {
	rules := androidRules{
		Default: "gateway",
		Apps:    map[string]androidAppRule{"app": {Route: "gateway", Local: true}},
		Groups:  map[string]string{"group": "gateway", "allowed": "direct"},
		IPs:     map[string]string{"192.0.2.1": "gateway"},
	}
	rules.restrictToBasic()
	if rules.Default != "reject" || rules.Apps["app"].Route != "reject" || rules.Groups["group"] != "reject" ||
		rules.IPs["192.0.2.1"] != "reject" || rules.Groups["allowed"] != "direct" {
		t.Fatalf("unexpected restricted policy: %+v", rules)
	}
}

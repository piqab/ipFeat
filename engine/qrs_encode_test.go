package engine

import (
	"encoding/base64"
	"math/rand"
	"testing"
)

func TestEncodeQRSReadsOnExistingScanner(t *testing.T) {
	const name = "Маршрут Android"
	random := rand.New(rand.NewSource(42))
	data := make([]byte, 2048)
	_, _ = random.Read(data)
	json := `{"outbounds":[{"tag":"test","type":"anytls","password":"` + base64.StdEncoding.EncodeToString(data) +
		`"}],"route":{"final":"test"}}`
	frames, err := EncodeQRS(name, json)
	if err != nil {
		t.Fatal(err)
	}
	if len(frames) < 4 {
		t.Fatalf("expected a multi-frame stream, got %d frames", len(frames))
	}
	var reader QRSReader
	for i := len(frames) - 1; i > 0; i-- {
		if err := reader.Add(frames[i]); err != nil {
			t.Fatal(err)
		}
	}
	gotName, gotJSON, err := reader.Configuration()
	if err != nil || gotName != name || gotJSON != json {
		t.Fatalf("QR stream did not preserve the profile after missing a frame: name %q, error %v", gotName, err)
	}
}

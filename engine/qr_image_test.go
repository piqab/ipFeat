package engine

import (
	"bytes"
	"compress/gzip"
	"compress/zlib"
	"encoding/base64"
	"encoding/binary"
	"hash/crc32"
	"image"
	"image/color"
	"image/png"
	"testing"

	"github.com/makiuchi-d/gozxing"
	"github.com/makiuchi-d/gozxing/qrcode"
)

func TestImportProfileFromPNG(t *testing.T) {
	config := `{"outbounds":[{"type":"direct","tag":"direct"}],"route":{"final":"direct"}}`
	raw := binary.AppendUvarint(nil, 4)
	raw = append(raw, "test"...)
	raw = binary.BigEndian.AppendUint32(raw, 0)
	raw = binary.AppendUvarint(raw, uint64(len(config)))
	raw = append(raw, config...)
	packedProfile := bytes.NewBuffer([]byte{3, 1})
	profileWriter := gzip.NewWriter(packedProfile)
	if _, err := profileWriter.Write(raw); err != nil {
		t.Fatal(err)
	}
	if err := profileWriter.Close(); err != nil {
		t.Fatal(err)
	}
	metadata := `{"filename":"ipFeat.bpf"}`
	file := binary.BigEndian.AppendUint32(nil, uint32(len(metadata)))
	file = append(file, metadata...)
	file = binary.BigEndian.AppendUint32(file, uint32(packedProfile.Len()))
	file = append(file, packedProfile.Bytes()...)
	var compressed bytes.Buffer
	compressor := zlib.NewWriter(&compressed)
	if _, err := compressor.Write(file); err != nil {
		t.Fatal(err)
	}
	if err := compressor.Close(); err != nil {
		t.Fatal(err)
	}
	frame := make([]byte, 20+sliceSize)
	binary.LittleEndian.PutUint32(frame, 1)
	binary.LittleEndian.PutUint32(frame[8:], 1)
	binary.LittleEndian.PutUint32(frame[12:], uint32(compressed.Len()))
	binary.LittleEndian.PutUint32(frame[16:], crc32.ChecksumIEEE(file)^1)
	copy(frame[20:], compressed.Bytes())
	text := qrsPrefix + base64.StdEncoding.EncodeToString(frame)
	matrix, err := qrcode.NewQRCodeWriter().EncodeWithoutHint(text, gozxing.BarcodeFormat_QR_CODE, 600, 600)
	if err != nil {
		t.Fatal(err)
	}
	pixels := image.NewGray(image.Rect(0, 0, matrix.GetWidth(), matrix.GetHeight()))
	for y := range matrix.GetHeight() {
		for x := range matrix.GetWidth() {
			if !matrix.Get(x, y) {
				pixels.SetGray(x, y, color.Gray{Y: 255})
			}
		}
	}
	var encoded bytes.Buffer
	if err := png.Encode(&encoded, pixels); err != nil {
		t.Fatal(err)
	}
	var reader QRSReader
	if err := reader.AddImage(bytes.NewReader(encoded.Bytes())); err != nil {
		t.Fatal(err)
	}
	profile, err := reader.Profile()
	if err != nil || profile.Name != "test" || profile.Default != "direct" {
		t.Fatalf("PNG profile import failed: %v", err)
	}
}

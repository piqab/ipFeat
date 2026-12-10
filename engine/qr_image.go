package engine

import (
	"errors"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"io"

	"github.com/makiuchi-d/gozxing"
	"github.com/makiuchi-d/gozxing/qrcode"
)

// AddImage decodes one screenshot or photograph of an ipFeat QRS frame.
func (r *QRSReader) AddImage(source io.ReadSeeker) error {
	const maxImageBytes = 32 << 20
	config, _, err := image.DecodeConfig(io.LimitReader(source, maxImageBytes))
	if err != nil {
		return err
	}
	if config.Width <= 0 || config.Height <= 0 || config.Width > 8192 ||
		config.Height > 8192 || int64(config.Width)*int64(config.Height) > 16_000_000 {
		return errors.New("QR image dimensions exceed the supported limit")
	}
	if _, err := source.Seek(0, io.SeekStart); err != nil {
		return err
	}
	pixels, _, err := image.Decode(io.LimitReader(source, maxImageBytes))
	if err != nil {
		return err
	}
	bitmap, err := gozxing.NewBinaryBitmapFromImage(pixels)
	if err != nil {
		return err
	}
	result, err := qrcode.NewQRCodeReader().Decode(bitmap, nil)
	if err != nil {
		return err
	}
	return r.Add(result.GetText())
}

//go:build android

package main

/*
#include "bridge.h"
*/
import "C"

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"image"
	"image/png"
	"net"
	"runtime"
	"sync"
	"time"
	"unicode/utf16"
	"unsafe"

	"github.com/makiuchi-d/gozxing"
	"github.com/makiuchi-d/gozxing/qrcode"
	engine "github.com/piqab/ipFeat/engine"
	"golang.org/x/sys/unix"
)

var (
	vpnMu         sync.Mutex
	vpn           *engine.AndroidVPN
	vpnGeneration C.jlong
	qrMu          sync.Mutex
	qrGeneration  C.jlong
	qr            engine.QRSReader
)

type androidHooks struct{ generation C.jlong }

func (h androidHooks) Protect(fd int) bool {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	return C.ipfeat_protect(C.int64_t(h.generation), C.int(fd)) != 0
}
func (h androidHooks) Owner(transport int, source, destination string) string {
	return h.callback(0, transport, source, destination, false)
}
func (h androidHooks) Ask(identity, destination string, every bool) string {
	return h.callback(1, 0, identity, destination, every)
}
func (h androidHooks) callback(ask, transport int, first, second string, every bool) string {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	a, b := C.CString(first), C.CString(second)
	defer C.free(unsafe.Pointer(a))
	defer C.free(unsafe.Pointer(b))
	flag := C.int(0)
	if every {
		flag = 1
	}
	var length C.jint
	out := C.ipfeat_callback(C.int(ask), C.int64_t(h.generation), C.int(transport), a, b, flag, &length)
	if out == nil {
		return ""
	}
	defer C.free(unsafe.Pointer(out))
	return string(utf16.Decode(unsafe.Slice((*uint16)(unsafe.Pointer(out)), int(length))))
}

func javaString(env *C.JNIEnv, text C.jstring) string {
	if text == 0 {
		return ""
	}
	n := int(C.ipfeat_strlen(env, text))
	chars := C.ipfeat_chars(env, text)
	if chars == nil {
		return ""
	}
	defer C.ipfeat_release_chars(env, text, chars)
	return string(utf16.Decode(unsafe.Slice((*uint16)(unsafe.Pointer(chars)), n)))
}
func outputString(env *C.JNIEnv, text string) C.jstring {
	chars := utf16.Encode([]rune(text))
	return C.ipfeat_string(env, (*C.jchar)(unsafe.Pointer(unsafe.SliceData(chars))), C.jint(len(chars)))
}
func outputError(env *C.JNIEnv, err error) C.jstring {
	if err == nil {
		return outputString(env, "")
	}
	return outputString(env, err.Error())
}

//export Java_app_ipfeat_android_Native_start
func Java_app_ipfeat_android_Native_start(env *C.JNIEnv, klass C.jclass, generation C.jlong, fd C.jint, config, dns, serviceDNS C.jstring, connectionLog C.jboolean) C.jstring {
	if C.ipfeat_init(env, klass) == 0 {
		_ = unix.Close(int(fd))
		return outputString(env, "Could not initialize app control")
	}
	vpnMu.Lock()
	defer vpnMu.Unlock()
	if vpn != nil {
		_ = unix.Close(int(fd))
		return outputString(env, "App control is already running")
	}
	var err error
	vpn, err = engine.StartAndroidVPN(int(fd), javaString(env, config), javaString(env, dns), javaString(env, serviceDNS), androidHooks{generation}, connectionLog != 0)
	if err == nil {
		vpnGeneration = generation
	}
	return outputError(env, err)
}

//export Java_app_ipfeat_android_Native_stop
func Java_app_ipfeat_android_Native_stop(env *C.JNIEnv, klass C.jclass, generation C.jlong) {
	vpnMu.Lock()
	defer vpnMu.Unlock()
	if vpn != nil && generation == vpnGeneration {
		vpn.Close()
		vpn = nil
	}
}

//export Java_app_ipfeat_android_Native_update
func Java_app_ipfeat_android_Native_update(env *C.JNIEnv, _ C.jclass, generation C.jlong, rules C.jstring) C.jstring {
	vpnMu.Lock()
	defer vpnMu.Unlock()
	if vpn == nil || generation != vpnGeneration {
		return outputString(env, "App control is stopped")
	}
	return outputError(env, vpn.UpdateRules(javaString(env, rules)))
}

//export Java_app_ipfeat_android_Native_reload
func Java_app_ipfeat_android_Native_reload(env *C.JNIEnv, _ C.jclass, generation C.jlong, config C.jstring) C.jstring {
	vpnMu.Lock()
	defer vpnMu.Unlock()
	if vpn == nil || generation != vpnGeneration {
		return outputString(env, "App control is stopped")
	}
	return outputError(env, vpn.ReloadConfiguration(javaString(env, config)))
}

func activeVPN(generation C.jlong) *engine.AndroidVPN {
	vpnMu.Lock()
	defer vpnMu.Unlock()
	if vpnGeneration != generation {
		return nil
	}
	return vpn
}

//export Java_app_ipfeat_android_Native_traffic
func Java_app_ipfeat_android_Native_traffic(env *C.JNIEnv, _ C.jclass, generation C.jlong) C.jstring {
	active := activeVPN(generation)
	if active == nil {
		return outputString(env, "[]")
	}
	payload, err := json.Marshal(active.TrafficSnapshot())
	if err != nil {
		return outputString(env, "[]")
	}
	return outputString(env, string(payload))
}

//export Java_app_ipfeat_android_Native_topTraffic
func Java_app_ipfeat_android_Native_topTraffic(env *C.JNIEnv, _ C.jclass, generation C.jlong) C.jstring {
	active := activeVPN(generation)
	if active == nil {
		return outputString(env, "{}")
	}
	payload, err := json.Marshal(active.TopTraffic())
	if err != nil {
		return outputString(env, "{}")
	}
	return outputString(env, string(payload))
}

//export Java_app_ipfeat_android_Native_setConnectionLog
func Java_app_ipfeat_android_Native_setConnectionLog(env *C.JNIEnv, klass C.jclass, generation C.jlong, enabled C.jboolean) {
	if active := activeVPN(generation); active != nil {
		active.SetConnectionLog(enabled != 0)
	}
}

//export Java_app_ipfeat_android_Native_drainConnectionLog
func Java_app_ipfeat_android_Native_drainConnectionLog(env *C.JNIEnv, _ C.jclass, generation C.jlong) C.jstring {
	if active := activeVPN(generation); active != nil {
		if events := active.DrainConnectionLog(); len(events) != 0 {
			if payload, err := json.Marshal(events); err == nil {
				return outputString(env, string(payload))
			}
		}
	}
	return outputString(env, "[]")
}

//export Java_app_ipfeat_android_Native_activationExpiration
func Java_app_ipfeat_android_Native_activationExpiration(env *C.JNIEnv, _ C.jclass, input C.jstring) C.jlong {
	var activation engine.AndroidActivation
	if json.Unmarshal([]byte(javaString(env, input)), &activation) != nil {
		return 0
	}
	return C.jlong(engine.AndroidActivationExpiration(activation))
}

func provisioningSSHDial(generation C.jlong) (func(context.Context, string, string) (net.Conn, error), error) {
	if h := activeVPN(generation); h != nil {
		return h.DialProvisioningSSH, nil
	}
	if generation != 0 {
		return nil, errors.New("App control is transitioning. Retry when it is ready.")
	}
	return (&net.Dialer{Timeout: 20 * time.Second}).DialContext, nil
}

//export Java_app_ipfeat_android_Native_probeServerSSH
func Java_app_ipfeat_android_Native_probeServerSSH(env *C.JNIEnv, _ C.jclass, generation C.jlong, host C.jstring, port C.jint, proof C.jstring) C.jstring {
	var activation engine.AndroidActivation
	if json.Unmarshal([]byte(javaString(env, proof)), &activation) != nil || engine.AndroidActivationExpiration(activation) == 0 {
		return outputString(env, "Android activation required")
	}
	dial, err := provisioningSSHDial(generation)
	if err != nil {
		return outputError(env, err)
	}
	ctx, cancel := context.WithDeadline(context.Background(), time.Unix(engine.AndroidActivationExpiration(activation), 0))
	defer cancel()
	fingerprint, err := engine.ProbeServerSSH(ctx, javaString(env, host), int(port), dial)
	if err != nil {
		return outputError(env, err)
	}
	return outputString(env, fingerprint)
}

//export Java_app_ipfeat_android_Native_removeServer
func Java_app_ipfeat_android_Native_removeServer(env *C.JNIEnv, _ C.jclass, generation C.jlong, request, proof C.jstring) C.jstring {
	var access engine.ServerRemovalRequest
	var activation engine.AndroidActivation
	if json.Unmarshal([]byte(javaString(env, request)), &access) != nil {
		return outputString(env, "Invalid server form")
	}
	if json.Unmarshal([]byte(javaString(env, proof)), &activation) != nil || engine.AndroidActivationExpiration(activation) == 0 {
		return outputString(env, "Android activation required")
	}
	dial, err := provisioningSSHDial(generation)
	if err != nil {
		return outputError(env, err)
	}
	return outputError(env, engine.RemoveAndroidServer(context.Background(), access, activation, dial))
}

//export Java_app_ipfeat_android_Native_installServer
func Java_app_ipfeat_android_Native_installServer(env *C.JNIEnv, _ C.jclass, generation C.jlong, request, proof C.jstring, amd64, arm64 C.jbyteArray) C.jstring {
	var access engine.ServerInstallRequest
	var activation engine.AndroidActivation
	if err := json.Unmarshal([]byte(javaString(env, request)), &access); err != nil {
		return outputString(env, "Invalid server form")
	}
	if err := json.Unmarshal([]byte(javaString(env, proof)), &activation); err != nil || engine.AndroidActivationExpiration(activation) == 0 {
		return outputString(env, "Android activation required")
	}
	archives := map[string][]byte{}
	for arch, input := range map[string]C.jbyteArray{"amd64": amd64, "arm64": arm64} {
		if input == 0 {
			return outputString(env, "Missing server archive")
		}
		size := int(C.ipfeat_array_length(env, input))
		if size < 1 || size > 32<<20 {
			return outputString(env, "Invalid server archive")
		}
		data := make([]byte, size)
		C.ipfeat_read_bytes(env, input, C.jint(size), unsafe.Pointer(&data[0]))
		archives[arch] = data
	}
	dial, err := provisioningSSHDial(generation)
	if err != nil {
		return outputError(env, err)
	}
	result, err := engine.AndroidInstallServer(context.Background(), access, activation,
		func(arch string) ([]byte, error) { return archives[arch], nil }, dial)
	if err != nil {
		return outputString(env, err.Error())
	}
	payload, err := json.Marshal(result)
	if err != nil {
		return outputError(env, err)
	}
	return outputString(env, string(payload))
}

//export Java_app_ipfeat_android_Native_validate
func Java_app_ipfeat_android_Native_validate(env *C.JNIEnv, _ C.jclass, config C.jstring) C.jstring {
	return outputError(env, engine.ValidateAndroidConfiguration(javaString(env, config)))
}

//export Java_app_ipfeat_android_Native_encodeQRS
func Java_app_ipfeat_android_Native_encodeQRS(env *C.JNIEnv, _ C.jclass, name, config C.jstring) C.jstring {
	frames, err := engine.EncodeQRS(javaString(env, name), javaString(env, config))
	if err != nil {
		return outputError(env, err)
	}
	payload, err := json.Marshal(frames)
	if err != nil {
		return outputError(env, err)
	}
	return outputString(env, string(payload))
}

//export Java_app_ipfeat_android_Native_renderQR
func Java_app_ipfeat_android_Native_renderQR(env *C.JNIEnv, _ C.jclass, text C.jstring) C.jstring {
	frame := javaString(env, text)
	if len(frame) > 800 {
		return outputString(env, "")
	}
	matrix, err := qrcode.NewQRCodeWriter().EncodeWithoutHint(frame, gozxing.BarcodeFormat_QR_CODE, 560, 560)
	if err != nil {
		return outputString(env, "")
	}
	pixels := image.NewGray(image.Rect(0, 0, matrix.GetWidth(), matrix.GetHeight()))
	for y := 0; y < matrix.GetHeight(); y++ {
		for x := 0; x < matrix.GetWidth(); x++ {
			if !matrix.Get(x, y) {
				pixels.Pix[y*pixels.Stride+x] = 255
			}
		}
	}
	var pngFile bytes.Buffer
	if err := png.Encode(&pngFile, pixels); err != nil {
		return outputString(env, "")
	}
	return outputString(env, base64.StdEncoding.EncodeToString(pngFile.Bytes()))
}

//export Java_app_ipfeat_android_Native_resetQR
func Java_app_ipfeat_android_Native_resetQR(env *C.JNIEnv, klass C.jclass) C.jlong {
	qrMu.Lock()
	defer qrMu.Unlock()
	qrGeneration++
	qr = engine.QRSReader{}
	return qrGeneration
}

//export Java_app_ipfeat_android_Native_qrFrame
func Java_app_ipfeat_android_Native_qrFrame(env *C.JNIEnv, _ C.jclass, generation C.jlong, data C.jbyteArray, width, height C.jint) C.jstring {
	w, h := int(width), int(height)
	if data == 0 || w <= 0 || h <= 0 || w > 4096 || h > 4096 || int(C.ipfeat_array_length(env, data)) < w*h {
		return outputString(env, "")
	}
	pixels := make([]byte, w*h)
	C.ipfeat_read_bytes(env, data, C.jint(len(pixels)), unsafe.Pointer(&pixels[0]))
	bitmap, err := gozxing.NewBinaryBitmapFromImage(&image.Gray{Pix: pixels, Stride: w, Rect: image.Rect(0, 0, w, h)})
	if err != nil {
		return outputString(env, "")
	}
	code, err := qrcode.NewQRCodeReader().Decode(bitmap, map[gozxing.DecodeHintType]interface{}{gozxing.DecodeHintType_TRY_HARDER: true})
	if err != nil {
		return outputString(env, "")
	}
	qrMu.Lock()
	defer qrMu.Unlock()
	if generation != qrGeneration {
		return outputString(env, "")
	}
	if err = qr.Add(code.GetText()); err != nil {
		result, _ := json.Marshal(map[string]any{"error": err.Error()})
		return outputString(env, string(result))
	}
	got, total := qr.Progress()
	result := map[string]any{"received": got, "total": total}
	if got == total {
		name, configuration, err := qr.Configuration()
		if err != nil {
			result["error"] = err.Error()
		} else {
			result["name"] = name
			result["configuration"] = configuration
		}
	}
	encoded, _ := json.Marshal(result)
	return outputString(env, string(encoded))
}

func main() {}

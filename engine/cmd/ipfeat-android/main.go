//go:build android

package main

/*
#include "bridge.h"
*/
import "C"

import (
	"encoding/json"
	"image"
	"runtime"
	"sync"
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
func Java_app_ipfeat_android_Native_start(env *C.JNIEnv, klass C.jclass, generation C.jlong, fd C.jint, config, dns C.jstring) C.jstring {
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
	vpn, err = engine.StartAndroidVPN(int(fd), javaString(env, config), javaString(env, dns), androidHooks{generation})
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

//export Java_app_ipfeat_android_Native_validate
func Java_app_ipfeat_android_Native_validate(env *C.JNIEnv, _ C.jclass, config C.jstring) C.jstring {
	return outputError(env, engine.ValidateAndroidConfiguration(javaString(env, config)))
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

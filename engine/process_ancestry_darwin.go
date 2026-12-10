//go:build darwin && !ios

package engine

import (
	"encoding/binary"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

// proc_bsdinfo is 136 bytes on Darwin. These offsets are defined in
// <sys/proc_info.h>; reject a short result rather than using incomplete data.
const darwinBSDInfoSize = 136

type darwinBSDInfo struct {
	pid, ppid uint32
	uid       int32
	startSec  uint64
	startUSec uint64
}

func readDarwinBSDInfo(pid uint32) (darwinBSDInfo, bool) {
	var buf [darwinBSDInfoSize]byte
	n, _, errno := syscall.Syscall6(syscall.SYS_PROC_INFO, 2, uintptr(pid), 3, 0,
		uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
	if errno != 0 || n != uintptr(len(buf)) {
		// macOS can hide PROC_PIDTBSDINFO for the setuid login process even
		// though kern.proc.pid still exposes its stable PID, parent and start time.
		info, err := unix.SysctlKinfoProc("kern.proc.pid", int(pid))
		if err != nil || info.Proc.P_pid != int32(pid) || info.Proc.P_starttime.Sec <= 0 {
			return darwinBSDInfo{}, false
		}
		return darwinBSDInfo{
			pid: uint32(info.Proc.P_pid), ppid: uint32(info.Eproc.Ppid),
			uid:       int32(info.Eproc.Ucred.Uid),
			startSec:  uint64(info.Proc.P_starttime.Sec),
			startUSec: uint64(info.Proc.P_starttime.Usec),
		}, true
	}
	return darwinBSDInfo{
		pid:       binary.NativeEndian.Uint32(buf[12:16]),
		ppid:      binary.NativeEndian.Uint32(buf[16:20]),
		uid:       int32(binary.NativeEndian.Uint32(buf[20:24])),
		startSec:  binary.NativeEndian.Uint64(buf[120:128]),
		startUSec: binary.NativeEndian.Uint64(buf[128:136]),
	}, true
}

func sameDarwinProcess(a, b darwinBSDInfo) bool {
	return a.pid == b.pid && a.ppid == b.ppid && a.uid == b.uid &&
		a.startSec == b.startSec && a.startUSec == b.startUSec
}

// darwinAncestorPaths returns verified same-user ancestors. macOS terminals
// commonly place the root-owned /usr/bin/login between the terminal and shell;
// only that exact system binary may bridge the UID boundary.
func darwinAncestorPaths(pid uint32, socketUID int32) []string {
	return darwinAncestorPathsWith(pid, socketUID, readDarwinBSDInfo, getExecPathFromPID)
}

func darwinAncestorPathsWith(
	pid uint32, socketUID int32,
	read func(uint32) (darwinBSDInfo, bool),
	executable func(uint32) (string, error),
) []string {
	child, ok := read(pid)
	if !ok || child.pid != pid || child.uid != socketUID {
		return nil
	}
	paths := make([]string, 0, 4)
	seen := map[uint32]bool{pid: true}
	crossedLogin := false
	for depth := 0; depth < 16 && child.ppid > 1 && !seen[child.ppid]; depth++ {
		parentPID := child.ppid
		seen[parentPID] = true
		parent, ok := read(parentPID)
		loginBridge := parent.uid == 0 && !crossedLogin
		if !ok || parent.pid != parentPID || (parent.uid != socketUID && !loginBridge) ||
			parent.startSec > child.startSec ||
			(parent.startSec == child.startSec && parent.startUSec > child.startUSec) {
			break
		}
		path, err := executable(parentPID)
		verified, stillRunning := read(parentPID)
		if err != nil || !stillRunning || !sameDarwinProcess(parent, verified) || path == "" {
			break
		}
		if loginBridge {
			if path != "/usr/bin/login" {
				break
			}
			crossedLogin = true
			child = parent
			continue
		}
		paths = append(paths, path)
		child = parent
	}
	return paths
}

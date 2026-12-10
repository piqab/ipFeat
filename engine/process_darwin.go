//go:build darwin && !ios

package engine

import (
	"encoding/binary"
	"net/netip"
	"strconv"
	"strings"
	"syscall"
	"unsafe"

	"golang.org/x/sys/unix"
)

var darwinPCBSize = func() int {
	release, _ := unix.Sysctl("kern.osrelease")
	major, _, _ := strings.Cut(release, ".")
	version, _ := strconv.Atoi(major)
	if version >= 22 {
		return 408
	}
	return 384
}()

// Darwin's PCB data contains the original application socket, not the socket
// created by the system TUN stack. Never cache a PID by socket tuple.
func socketOwner(network string, source, destination netip.AddrPort) processOwner {
	if !source.Addr().Unmap().Is4() || !destination.Addr().Unmap().Is4() {
		return processOwner{}
	}
	entrySize, key := darwinPCBSize, "net.inet.udp.pcblist_n"
	if network == "tcp" {
		entrySize, key = entrySize+208, "net.inet.tcp.pcblist_n"
	}
	data, err := unix.SysctlRaw(key)
	if err != nil {
		return processOwner{}
	}

	type candidate struct{ pid, uid uint32 }
	var matches [3]candidate
	var seen, ambiguous [3]bool
	for offset := 24; offset+entrySize <= len(data); offset += entrySize {
		entry := data[offset : offset+entrySize]
		if entry[44]&1 == 0 || binary.BigEndian.Uint16(entry[18:20]) != source.Port() {
			continue
		}
		local := netip.AddrFrom4([4]byte(entry[76:80]))
		remote := netip.AddrFrom4([4]byte(entry[60:64]))
		rank := 0
		if local != source.Addr().Unmap() || remote != destination.Addr().Unmap() ||
			binary.BigEndian.Uint16(entry[16:18]) != destination.Port() {
			// Only unconnected UDP sockets may be attributed by their local binding.
			if network != "udp" || !remote.IsUnspecified() || binary.BigEndian.Uint16(entry[16:18]) != 0 {
				continue
			}
			switch {
			case local == source.Addr().Unmap():
				rank = 1
			case local.IsUnspecified():
				rank = 2
			default:
				continue
			}
		}
		found := candidate{pid: binary.NativeEndian.Uint32(entry[172:176]), uid: binary.NativeEndian.Uint32(entry[168:172])}
		if seen[rank] && matches[rank] != found {
			ambiguous[rank] = true
		}
		matches[rank], seen[rank] = found, true
	}
	for rank, found := range matches {
		if !seen[rank] {
			continue
		}
		if ambiguous[rank] || found.pid == 0 {
			return processOwner{}
		}
		before, ok := readDarwinBSDInfo(found.pid)
		if !ok || before.pid != found.pid || before.uid != int32(found.uid) {
			return processOwner{}
		}
		path, err := getExecPathFromPID(found.pid)
		after, ok := readDarwinBSDInfo(found.pid)
		if err != nil || !ok || path == "" || !sameDarwinProcess(before, after) {
			return processOwner{}
		}
		return processOwner{path: path, pid: found.pid, uid: found.uid,
			start: before.startSec*1_000_000 + before.startUSec, ancestors: darwinAncestorPaths(found.pid, int32(found.uid))}
	}
	return processOwner{}
}

func getExecPathFromPID(pid uint32) (string, error) {
	var path [4096]byte
	_, _, errno := syscall.Syscall6(syscall.SYS_PROC_INFO, 2, uintptr(pid), 11, 0,
		uintptr(unsafe.Pointer(&path[0])), uintptr(len(path)))
	if errno != 0 {
		return "", errno
	}
	// PROC_PIDPATHINFO writes a NUL-terminated path and can return zero on success.
	return unix.ByteSliceToString(path[:]), nil
}

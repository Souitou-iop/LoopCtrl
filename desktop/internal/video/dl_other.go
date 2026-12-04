//go:build !(darwin || freebsd || linux || netbsd || windows)

package video

import "errors"

func openLibrary(string) (uintptr, error) {
	return 0, errors.New("video: dynamic library loading unsupported on this platform")
}

func lookupSymbol(uintptr, string) (uintptr, error) {
	return 0, errors.New("video: symbol lookup unsupported on this platform")
}

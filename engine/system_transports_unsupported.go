//go:build (!darwin || ios) && !android

package engine

import (
	"context"
	"encoding/json"
	"errors"
)

func newSystemTransports(_ context.Context, _ []json.RawMessage) (systemTransports, error) {
	return nil, errors.New("system capture is available on macOS in this build")
}

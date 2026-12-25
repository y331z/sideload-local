package assets

import "sync/atomic"

var (
	downloadedBytes atomic.Int64
	assetsLoaded    atomic.Bool
)

func reportDownloaded(count int64) {
	if count > 0 {
		downloadedBytes.Add(count)
	}
}

func DownloadedBytes() int64 { return downloadedBytes.Load() }

func Loaded() bool { return assetsLoaded.Load() }

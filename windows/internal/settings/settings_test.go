package settings

import (
	"os"
	"testing"

	"github.com/kadaliao/mytizi/windows/internal/config"
	"github.com/kadaliao/mytizi/windows/internal/paths"
)

// gstatic 会被自带国内分流的中转节点直连，测不到境外那一段；旧设置里存的默认值要换掉，用户自己填的不动。
func TestLegacyHealthCheckURLIsMigrated(t *testing.T) {
	store := NewStore(paths.User{Support: t.TempDir()})
	for saved, want := range map[string]string{
		config.LegacyHealthCheckURL: config.DefaultHealthCheckURL,
		"":                          config.DefaultHealthCheckURL,
		"https://example.com/204":   "https://example.com/204",
	} {
		if err := os.WriteFile(store.Paths.Settings(), []byte(`{"healthCheckURL": "`+saved+`"}`), 0o600); err != nil {
			t.Fatal(err)
		}
		if got := store.Load().HealthCheckURL; got != want {
			t.Errorf("%q 读出来是 %q，应为 %q", saved, got, want)
		}
	}
}

package main

import (
	"archive/zip"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"time"

	cookiejar "github.com/juju/persistent-cookiejar"
	"github.com/majd/ipatool/v2/internal/sap/assets"
	"github.com/majd/ipatool/v2/pkg/appstore"
	"github.com/majd/ipatool/v2/pkg/util/operatingsystem"
	"github.com/schollz/progressbar/v3"
	"howett.net/plist"
)

type initConfig struct {
	StateDirectory string `json:"stateDirectory"`

	KeychainKey string `json:"keychainKey"`

	HomeDirectory      string `json:"homeDirectory"`
	TemporaryDirectory string `json:"temporaryDirectory"`
}

type core struct {
	config   initConfig
	store    appstore.AppStore
	keychain *fileKeychain
	jar      *cookiejar.Jar
}

var (
	current   *core
	currentMu sync.Mutex

	callMu sync.Mutex
)

func initialise(cfg initConfig) error {
	if cfg.StateDirectory == "" || !filepath.IsAbs(cfg.StateDirectory) {
		return errors.New("state directory must be an absolute path")
	}

	key, err := hex.DecodeString(cfg.KeychainKey)
	if err != nil {
		return fmt.Errorf("keychain key: %w", err)
	}

	if filepath.IsAbs(cfg.HomeDirectory) {
		if err := os.Setenv("HOME", cfg.HomeDirectory); err != nil {
			return fmt.Errorf("set home directory: %w", err)
		}
	}

	if filepath.IsAbs(cfg.TemporaryDirectory) {
		if err := os.Setenv("TMPDIR", cfg.TemporaryDirectory); err != nil {
			return fmt.Errorf("set temporary directory: %w", err)
		}
	}

	if err := os.MkdirAll(cfg.StateDirectory, 0o700); err != nil {
		return fmt.Errorf("create state directory: %w", err)
	}

	system := operatingsystem.New()

	keychain, err := newFileKeychain(filepath.Join(cfg.StateDirectory, "keychain.bin"), key)
	if err != nil {
		return err
	}

	machine, err := newDeviceMachine(cfg.StateDirectory, system)
	if err != nil {
		return err
	}

	jar, err := cookiejar.New(&cookiejar.Options{Filename: filepath.Join(cfg.StateDirectory, "cookies")})
	if err != nil {
		return fmt.Errorf("open cookie jar: %w", err)
	}

	currentMu.Lock()
	current = &core{
		config: cfg,
		store: appstore.NewAppStore(appstore.Args{
			Keychain:        keychain,
			CookieJar:       jar,
			OperatingSystem: system,
			Machine:         machine,
		}),
		keychain: keychain,
		jar:      jar,
	}
	currentMu.Unlock()

	return nil
}

func dispatch(op int64, method string, raw []byte) (any, error) {
	started := time.Now()
	quiet := method == "versionMetadata" || method == "accountInfo" || method == "packageInfo"

	if !quiet {
		logInfo("%s: started", method)
	}

	result, err := run(op, method, raw)

	elapsed := time.Since(started).Round(100 * time.Millisecond)

	switch {
	case err != nil && method == "accountInfo" && errors.Is(err, errNotSignedIn):

	case err != nil && errors.Is(err, appstore.ErrInvalidAuthCode):
		logWarn("%s: Apple rejected the 2FA code (%s)", method, elapsed)
	case err != nil && errors.Is(err, appstore.ErrAuthCodeRequired):
		logInfo("%s: Apple asked for a 2FA code (%s)", method, elapsed)
	case err != nil:
		logError("%s failed after %s: %v", method, elapsed, err)
	case !quiet:
		logInfo("%s: finished in %s", method, elapsed)
	}

	return result, err
}

func run(op int64, method string, raw []byte) (any, error) {
	currentMu.Lock()
	c := current
	currentMu.Unlock()

	if c == nil {
		return nil, errors.New("core is not initialised")
	}

	if method == "packageInfo" {
		var args struct {
			Path string `json:"path"`
		}
		if err := json.Unmarshal(raw, &args); err != nil {
			return nil, err
		}

		info, err := readBundleInfo(args.Path)
		if err != nil {
			return nil, err
		}

		return downloadResult{Path: args.Path, BundleID: info.BundleID, DisplayVersion: info.Version, Build: info.Build, Name: info.Name}, nil
	}

	callMu.Lock()
	defer callMu.Unlock()

	switch method {
	case "logout":
		return nil, c.logout()
	case "addAccount":
		_ = c.jar.Save()

		return nil, c.addAccount()
	case "switchAccount":
		var args struct {
			Email string `json:"email"`
		}
		if err := json.Unmarshal(raw, &args); err != nil {
			return nil, err
		}

		_ = c.jar.Save()

		return nil, c.switchAccount(args.Email)
	}

	defer func() { _ = c.jar.Save() }()

	ctx := operations.context(op)
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	switch method {
	case "accountInfo":
		return c.accountInfo()
	case "login":
		var args loginArgs
		if err := json.Unmarshal(raw, &args); err != nil {
			return nil, err
		}

		return c.login(op, args)
	case "forgetPassword":
		return nil, c.forgetPassword()
	case "accounts":
		return c.listAccounts()
	case "lookup":
		var args appArgs
		if err := json.Unmarshal(raw, &args); err != nil {
			return nil, err
		}

		return c.lookup(args)
	case "listVersions":
		var args appArgs
		if err := json.Unmarshal(raw, &args); err != nil {
			return nil, err
		}

		operations.setPhase(op, "listingVersions")
		logInfo("Looking up versions for %s", describeApp(args))

		return c.listVersions(ctx, args)
	case "getLicence":
		var args appArgs
		if err := json.Unmarshal(raw, &args); err != nil {
			return nil, err
		}

		operations.setPhase(op, "acquiringLicense")

		account, app, platform, err := c.resolveApp(args)
		if err != nil {
			return nil, err
		}

		_, err = c.acquireFreeLicence(account, app, platform)

		return struct{}{}, err
	case "versionMetadata":
		var args versionArgs
		if err := json.Unmarshal(raw, &args); err != nil {
			return nil, err
		}

		return c.versionMetadata(ctx, args)
	case "download":
		var args downloadArgs
		if err := json.Unmarshal(raw, &args); err != nil {
			return nil, err
		}

		return c.download(ctx, op, args)
	default:
		return nil, fmt.Errorf("unknown method %q", method)
	}
}

type accountResult struct {
	Email      string `json:"email"`
	Name       string `json:"name"`
	StoreFront string `json:"storeFront"`
}

func (c *core) accountInfo() (any, error) {
	info, err := c.store.AccountInfo()
	if err != nil {
		return nil, errNotSignedIn
	}

	return accountResult{Email: info.Account.Email, Name: info.Account.Name, StoreFront: info.Account.StoreFront}, nil
}

type loginArgs struct {
	Email            string `json:"email"`
	Password         string `json:"password"`
	Code             string `json:"code"`
	RememberPassword *bool  `json:"rememberPassword"`
}

func (c *core) login(op int64, args loginArgs) (any, error) {
	if strings.TrimSpace(args.Code) == "" {
		logInfo("Signing in as %s", maskEmail(args.Email))
	} else {
		logInfo("Sending 2FA code for %s", maskEmail(args.Email))
	}

	out, err := c.signIn(op, args.Email, args.Password, args.Code)
	if err != nil {
		return nil, err
	}

	logInfo("Signed in as %s (storefront %s)", maskEmail(out.Account.Email), out.Account.StoreFront)

	if args.RememberPassword != nil && !*args.RememberPassword {
		if err := c.forgetPassword(); err != nil {
			logWarn("Could not remove the saved password: %v", err)
		}
	}

	if err := c.rememberCurrentAccount(); err != nil {
		logWarn("Could not save this Apple ID for switching: %v", err)
	}

	return accountResult{Email: out.Account.Email, Name: out.Account.Name, StoreFront: out.Account.StoreFront}, nil
}

const componentsEstimate = 242_000_000

func (c *core) signIn(op int64, email, password, code string) (appstore.LoginOutput, error) {
	watch := watchSignIn(op)
	defer watch.stop()

	return c.store.Login(appstore.LoginInput{
		Email:    strings.TrimSpace(email),
		Password: password,
		AuthCode: strings.TrimSpace(code),
	})
}

type signInWatch struct {
	stop func()
}

func watchSignIn(op int64) signInWatch {
	done := make(chan struct{})

	go func() {
		ticker := time.NewTicker(250 * time.Millisecond)
		defer ticker.Stop()

		start := assets.DownloadedBytes()
		wasLoaded := assets.Loaded()
		lastLogged := int64(0)

		for {
			if loaded := assets.Loaded(); !loaded {
				fetched := assets.DownloadedBytes() - start
				if fetched > 0 {
					total := int64(componentsEstimate)
					if fetched >= total*99/100 {
						total = fetched + fetched/50
					}

					operations.setProgress(op, "downloadingComponents", fetched, total)

					if fetched-lastLogged >= 10_000_000 {
						lastLogged = fetched
						logInfo("Downloaded %s of Apple components", megabytes(fetched))
					}
				} else {
					operations.setPhase(op, "preparing")
				}
			} else {
				if !wasLoaded {
					wasLoaded = true
					if fetched := assets.DownloadedBytes() - start; fetched > 0 {
						logInfo("Apple components ready: %s downloaded and cached", megabytes(fetched))
					} else {
						logInfo("Apple components loaded from cache")
					}

					logInfo("Setting up device identity and contacting Apple")
				}

				operations.setPhase(op, "signingIn")
			}

			select {
			case <-done:
				return
			case <-ticker.C:
			}
		}
	}()

	var once sync.Once

	return signInWatch{
		stop: func() { once.Do(func() { close(done) }) },
	}
}

func (c *core) forgetPassword() error {
	if err := c.forgetSavedPasswords(); err != nil {
		return err
	}

	data, err := c.keychain.Get("account")
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}

	if err != nil {
		return err
	}

	account := map[string]any{}
	if err := json.Unmarshal(data, &account); err != nil {
		return err
	}

	if _, ok := account["password"]; !ok {
		return nil
	}

	delete(account, "password")

	updated, err := json.Marshal(account)
	if err != nil {
		return err
	}

	if err := c.keychain.Set("account", updated); err != nil {
		return err
	}

	logInfo("Removed the saved Apple ID password from this device")

	return nil
}

func describeApp(args appArgs) string {
	if args.BundleID != "" {
		return args.BundleID
	}

	return fmt.Sprintf("app ID %d", args.AppID)
}

func (c *core) logout() error {
	if others, err := c.otherSavedAccounts(); err == nil && len(others) > 0 {
		_ = c.store.Revoke()

		if err := c.storeSavedAccounts(others); err != nil {
			return err
		}

		if err := c.removeKeychainItem(kbsyncKey); err != nil {
			return err
		}

		logInfo("Signed out; %d other Apple ID(s) are still saved", len(others))

		return initialise(c.config)
	}

	_ = c.store.Revoke()

	if err := c.keychain.wipe(); err != nil {
		return err
	}

	if err := os.Remove(filepath.Join(c.config.StateDirectory, "cookies")); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}

	return initialise(c.config)
}

func (c *core) otherSavedAccounts() (map[string]json.RawMessage, error) {
	saved, err := c.savedAccounts()
	if err != nil {
		return nil, err
	}

	if account, err := c.account(); err == nil {
		delete(saved, accountKey(account.Email))
	}

	return saved, nil
}

type appArgs struct {
	AppID    int64  `json:"appId"`
	BundleID string `json:"bundleId"`
	Platform string `json:"platform"`
}

type appResult struct {
	ID       int64   `json:"id"`
	BundleID string  `json:"bundleId"`
	Name     string  `json:"name"`
	Version  string  `json:"version"`
	Price    float64 `json:"price"`
}

func (c *core) account() (appstore.Account, error) {
	info, err := c.store.AccountInfo()
	if err != nil {
		return appstore.Account{}, errNotSignedIn
	}

	return info.Account, nil
}

func (c *core) resolveApp(args appArgs) (appstore.Account, appstore.App, appstore.Platform, error) {
	account, err := c.account()
	if err != nil {
		return appstore.Account{}, appstore.App{}, "", err
	}

	platform, err := appstore.ParsePlatform(args.Platform)
	if err != nil {
		return appstore.Account{}, appstore.App{}, "", err
	}

	app := appstore.App{ID: args.AppID, BundleID: args.BundleID}

	out, err := c.store.Lookup(appstore.LookupInput{
		Account:  account,
		AppID:    args.AppID,
		BundleID: args.BundleID,
		Platform: platform,
	})

	switch {
	case err == nil:
		app = out.App
	case errors.Is(err, appstore.ErrAppNotFound) && args.AppID != 0:

	default:
		return appstore.Account{}, appstore.App{}, "", err
	}

	return account, app, platform, nil
}

func (c *core) lookup(args appArgs) (any, error) {
	_, app, _, err := c.resolveApp(args)
	if err != nil {
		return nil, err
	}

	return appResult{ID: app.ID, BundleID: app.BundleID, Name: app.Name, Version: app.Version, Price: app.Price}, nil
}

type versionsResult struct {
	App      appResult `json:"app"`
	Versions []string  `json:"versions"`
	Latest   string    `json:"latest"`
}

func (c *core) acquireFreeLicence(account appstore.Account, app appstore.App, platform appstore.Platform) (appstore.Account, error) {
	if app.Price > 0 {
		return account, appstore.ErrLicenseRequired
	}

	logInfo("This Apple ID has no licence for %s; getting it (free apps only)", app.BundleID)

	err := c.store.Purchase(appstore.PurchaseInput{Account: account, App: app, Platform: platform})
	if err != nil && !errors.Is(err, appstore.ErrLicenseAlreadyExists) {
		return account, err
	}

	if refreshed, accountErr := c.account(); accountErr == nil {
		account = refreshed
	}

	return account, nil
}

func (c *core) listVersions(ctx context.Context, args appArgs) (any, error) {
	account, app, platform, err := c.resolveApp(args)
	if err != nil {
		return nil, err
	}

	out, err := c.store.ListVersions(appstore.ListVersionsInput{
		Context:  ctx,
		Account:  account,
		App:      app,
		Platform: platform,
	})
	if err != nil {
		return nil, err
	}

	return versionsResult{
		App:      appResult{ID: app.ID, BundleID: app.BundleID, Name: app.Name, Version: app.Version, Price: app.Price},
		Versions: out.ExternalVersionIdentifiers,
		Latest:   out.LatestExternalVersionID,
	}, nil
}

type versionArgs struct {
	appArgs
	VersionID string `json:"versionId"`
}

type versionResult struct {
	VersionID      string `json:"versionId"`
	DisplayVersion string `json:"displayVersion"`
	ReleaseDate    string `json:"releaseDate,omitempty"`
}

func (c *core) versionMetadata(ctx context.Context, args versionArgs) (any, error) {
	account, err := c.account()
	if err != nil {
		return nil, err
	}

	platform, err := appstore.ParsePlatform(args.Platform)
	if err != nil {
		return nil, err
	}

	out, err := c.store.GetVersionMetadata(appstore.GetVersionMetadataInput{
		Context:   ctx,
		Account:   account,
		App:       appstore.App{ID: args.AppID, BundleID: args.BundleID},
		VersionID: args.VersionID,
		Platform:  platform,
	})
	if err != nil {
		return nil, err
	}

	result := versionResult{VersionID: args.VersionID, DisplayVersion: out.DisplayVersion}
	if !out.ReleaseDate.IsZero() {
		result.ReleaseDate = out.ReleaseDate.UTC().Format(time.RFC3339)
	}

	return result, nil
}

type downloadArgs struct {
	appArgs
	VersionID       string `json:"versionId"`
	OutputDirectory string `json:"outputDirectory"`

	AcquireLicense bool `json:"acquireLicense"`
}

type downloadResult struct {
	Path           string `json:"path"`
	BundleID       string `json:"bundleId"`
	DisplayVersion string `json:"displayVersion"`
	Build          string `json:"build,omitempty"`
	Name           string `json:"name"`
}

func (c *core) download(ctx context.Context, op int64, args downloadArgs) (any, error) {
	if args.OutputDirectory == "" || !filepath.IsAbs(args.OutputDirectory) {
		return nil, errors.New("output directory must be an absolute path")
	}

	if err := os.MkdirAll(args.OutputDirectory, 0o755); err != nil {
		return nil, fmt.Errorf("create output directory: %w", err)
	}

	operations.setPhase(op, "preparing")

	account, app, platform, err := c.resolveApp(args.appArgs)
	if err != nil {
		return nil, err
	}

	version := args.VersionID
	if version == "" {
		version = "latest"
	}

	logInfo("Downloading %s (%d), version ID %s", app.BundleID, app.ID, version)

	var out appstore.DownloadOutput

	reloggedIn, purchased := false, false

	for {
		if err := ctx.Err(); err != nil {
			return nil, err
		}

		bar := progressbar.NewOptions64(1, progressbar.OptionSetWriter(io.Discard))
		operations.track(op, "downloading", func() (int64, int64) {
			state := bar.State()

			return int64(state.CurrentBytes), bar.GetMax64()
		})

		out, err = c.store.Download(appstore.DownloadInput{
			Context:           ctx,
			Account:           account,
			App:               app,
			OutputPath:        args.OutputDirectory,
			Progress:          bar,
			ExternalVersionID: args.VersionID,
			Platform:          platform,
		})
		if err == nil {
			break
		}

		switch {
		case errors.Is(err, appstore.ErrPasswordTokenExpired) && !reloggedIn && account.Password != "":
			reloggedIn = true

			operations.setPhase(op, "signingIn")

			logInfo("Apple asked to sign in again; signing in with the saved account")

			login, loginErr := c.signIn(op, account.Email, account.Password, "")
			if loginErr != nil {
				return nil, loginErr
			}

			account = login.Account
		case errors.Is(err, appstore.ErrLicenseRequired) && args.AcquireLicense && !purchased:
			purchased = true

			operations.setPhase(op, "acquiringLicense")

			account, err = c.acquireFreeLicence(account, app, platform)
			if err != nil {
				return nil, err
			}
		default:
			return nil, err
		}
	}

	if info, statErr := os.Stat(out.DestinationPath); statErr == nil {
		logInfo("Downloaded %s (%s)", filepath.Base(out.DestinationPath), megabytes(info.Size()))
	}

	operations.setPhase(op, "finishing")

	if len(out.Sinfs) == 0 {
		logWarn("Apple sent no licence (sinf) with this download; the app may not open after installing")
	} else {
		logInfo("Writing %d licence file(s) into the IPA", len(out.Sinfs))
	}

	if len(out.Sinfs) > 0 {
		if err := c.store.ReplicateSinf(appstore.ReplicateSinfInput{Sinfs: out.Sinfs, PackagePath: out.DestinationPath}); err != nil {
			return nil, fmt.Errorf("write app licence into package: %w", err)
		}
	}

	result := downloadResult{Path: out.DestinationPath, BundleID: app.BundleID, Name: app.Name}
	if info, err := readBundleInfo(out.DestinationPath); err == nil {
		if info.BundleID != "" {
			result.BundleID = info.BundleID
		}

		result.DisplayVersion = info.Version
		result.Build = info.Build
		if info.Name != "" {
			result.Name = info.Name
		}
	}

	return result, nil
}

type bundleInfo struct {
	BundleID    string `plist:"CFBundleIdentifier"`
	Version     string `plist:"CFBundleShortVersionString"`
	Build       string `plist:"CFBundleVersion"`
	Name        string `plist:"CFBundleName"`
	DisplayName string `plist:"CFBundleDisplayName"`
}

func readBundleInfo(ipaPath string) (bundleInfo, error) {
	archive, err := zip.OpenReader(ipaPath)
	if err != nil {
		return bundleInfo{}, err
	}
	defer archive.Close()

	for _, file := range archive.File {
		parts := strings.Split(file.Name, "/")
		if len(parts) != 3 || parts[0] != "Payload" || !strings.HasSuffix(parts[1], ".app") || parts[2] != "Info.plist" {
			continue
		}

		reader, err := file.Open()
		if err != nil {
			return bundleInfo{}, err
		}

		data, err := io.ReadAll(io.LimitReader(reader, 8<<20))
		reader.Close()

		if err != nil {
			return bundleInfo{}, err
		}

		var info bundleInfo
		if _, err := plist.Unmarshal(data, &info); err != nil {
			return bundleInfo{}, err
		}

		if info.DisplayName != "" {
			info.Name = info.DisplayName
		}

		return info, nil
	}

	return bundleInfo{}, fmt.Errorf("no app Info.plist in %s", path.Base(ipaPath))
}

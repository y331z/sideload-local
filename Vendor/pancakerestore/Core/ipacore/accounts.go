package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"sort"
	"strings"

	"github.com/majd/ipatool/v2/pkg/appstore"
)

const (
	savedAccountsKey = "pancakerestore-accounts"
	kbsyncKey        = "kbsync-v1"
)

type savedAccountResult struct {
	Email      string `json:"email"`
	Name       string `json:"name"`
	StoreFront string `json:"storeFront"`
	Current    bool   `json:"current"`
}

func accountKey(email string) string {
	return strings.ToLower(strings.TrimSpace(email))
}

func (c *core) savedAccounts() (map[string]json.RawMessage, error) {
	data, err := c.keychain.Get(savedAccountsKey)
	if errors.Is(err, fs.ErrNotExist) {
		return map[string]json.RawMessage{}, nil
	}

	if err != nil {
		return nil, err
	}

	saved := map[string]json.RawMessage{}
	if err := json.Unmarshal(data, &saved); err != nil {
		return nil, fmt.Errorf("decode saved Apple IDs: %w", err)
	}

	return saved, nil
}

func (c *core) storeSavedAccounts(saved map[string]json.RawMessage) error {
	if len(saved) == 0 {
		return c.removeKeychainItem(savedAccountsKey)
	}

	data, err := json.Marshal(saved)
	if err != nil {
		return err
	}

	return c.keychain.Set(savedAccountsKey, data)
}

func (c *core) removeKeychainItem(key string) error {
	err := c.keychain.Remove(key)
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}

	return err
}

func (c *core) rememberCurrentAccount() error {
	data, err := c.keychain.Get("account")
	if errors.Is(err, fs.ErrNotExist) {
		return nil
	}

	if err != nil {
		return err
	}

	var account appstore.Account
	if err := json.Unmarshal(data, &account); err != nil || account.Email == "" {
		return err
	}

	saved, err := c.savedAccounts()
	if err != nil {
		return err
	}

	saved[accountKey(account.Email)] = append(json.RawMessage(nil), data...)

	return c.storeSavedAccounts(saved)
}

func (c *core) listAccounts() (any, error) {
	if err := c.rememberCurrentAccount(); err != nil {
		logWarn("Could not save the current Apple ID: %v", err)
	}

	saved, err := c.savedAccounts()
	if err != nil {
		return nil, err
	}

	current := ""
	if account, err := c.account(); err == nil {
		current = accountKey(account.Email)
	}

	list := []savedAccountResult{}

	for key, raw := range saved {
		var account appstore.Account
		if err := json.Unmarshal(raw, &account); err != nil {
			continue
		}

		list = append(list, savedAccountResult{
			Email:      account.Email,
			Name:       account.Name,
			StoreFront: account.StoreFront,
			Current:    key == current,
		})
	}

	sort.Slice(list, func(i, j int) bool { return accountKey(list[i].Email) < accountKey(list[j].Email) })

	return list, nil
}

func (c *core) switchAccount(email string) error {
	if err := c.rememberCurrentAccount(); err != nil {
		return err
	}

	saved, err := c.savedAccounts()
	if err != nil {
		return err
	}

	raw, ok := saved[accountKey(email)]
	if !ok {
		return fmt.Errorf("%s isn't saved on this device; sign in to add it", maskEmail(email))
	}

	if err := c.keychain.Set("account", raw); err != nil {
		return err
	}

	if err := c.removeKeychainItem(kbsyncKey); err != nil {
		return err
	}

	logInfo("Switched to %s", maskEmail(email))

	return initialise(c.config)
}

func (c *core) addAccount() error {
	if err := c.rememberCurrentAccount(); err != nil {
		return err
	}

	if err := c.removeKeychainItem("account"); err != nil {
		return err
	}

	if err := c.removeKeychainItem(kbsyncKey); err != nil {
		return err
	}

	logInfo("Ready to add another Apple ID; saved Apple IDs are kept")

	return initialise(c.config)
}

func (c *core) forgetSavedPasswords() error {
	saved, err := c.savedAccounts()
	if err != nil {
		return err
	}

	changed := false

	for key, raw := range saved {
		fields := map[string]any{}
		if err := json.Unmarshal(raw, &fields); err != nil {
			continue
		}

		if _, ok := fields["password"]; !ok {
			continue
		}

		delete(fields, "password")

		updated, err := json.Marshal(fields)
		if err != nil {
			return err
		}

		saved[key] = updated
		changed = true
	}

	if !changed {
		return nil
	}

	return c.storeSavedAccounts(saved)
}

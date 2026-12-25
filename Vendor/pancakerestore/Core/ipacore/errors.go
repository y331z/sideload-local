package main

import (
	"context"
	"errors"

	"github.com/majd/ipatool/v2/pkg/appstore"
)

var errNotSignedIn = errors.New("not signed in")

func classify(err error) *responseError {
	kind := "other"

	switch {
	case errors.Is(err, context.Canceled):
		kind = "cancelled"
	case errors.Is(err, errNotSignedIn):
		kind = "notSignedIn"
	case errors.Is(err, appstore.ErrInvalidAuthCode):
		kind = "invalidAuthCode"
	case errors.Is(err, appstore.ErrInvalidCredentials):
		kind = "invalidCredentials"
	case errors.Is(err, appstore.ErrAuthCodeRequired):
		kind = "authCodeRequired"
	case errors.Is(err, appstore.ErrLicenseRequired):
		kind = "licenseRequired"
	case errors.Is(err, appstore.ErrPasswordTokenExpired):
		kind = "passwordTokenExpired"
	case errors.Is(err, appstore.ErrSubscriptionRequired):
		kind = "subscriptionRequired"
	case errors.Is(err, appstore.ErrTemporarilyUnavailable):
		kind = "temporarilyUnavailable"
	case errors.Is(err, appstore.ErrAppNotFound):
		kind = "appNotFound"
	}

	return &responseError{Kind: kind, Message: err.Error()}
}

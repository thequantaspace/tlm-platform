/*
Copyright 2026 The TLM Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

package webhook

import (
	"context"
	"errors"
	"net/http"
	"sync/atomic"

	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// CacheReadiness is a readiness check that passes once the Tenant and ServiceBlueprint informers
// have synced, so the Service lists the pod only when the webhook answers from a full catalog.
// Add it to the manager as a Runnable and as a readyz check.
type CacheReadiness struct {
	Cache  cache.Cache
	synced atomic.Bool
}

// Start creates both informers, if nothing has yet, and waits for them to sync.
func (c *CacheReadiness) Start(ctx context.Context) error {
	for _, obj := range []client.Object{&tlmv1alpha1.Tenant{}, &tlmv1alpha1.ServiceBlueprint{}} {
		if _, err := c.Cache.GetInformer(ctx, obj); err != nil {
			return err
		}
	}
	if c.Cache.WaitForCacheSync(ctx) {
		c.synced.Store(true)
	}
	return nil
}

// NeedLeaderElection is false: a replica that isn't leader still serves the webhook.
func (c *CacheReadiness) NeedLeaderElection() bool { return false }

var errCacheNotSynced = errors.New("the Tenant and ServiceBlueprint cache has not synced")

// Check is the readyz checker.
func (c *CacheReadiness) Check(*http.Request) error {
	if !c.synced.Load() {
		return errCacheNotSynced
	}
	return nil
}

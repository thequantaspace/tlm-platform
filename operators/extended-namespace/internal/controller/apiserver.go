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

package controller

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"slices"

	discoveryv1 "k8s.io/api/discovery/v1"
	"k8s.io/apimachinery/pkg/fields"
	"k8s.io/apimachinery/pkg/types"
	ctrlbuilder "sigs.k8s.io/controller-runtime/pkg/builder"
	"sigs.k8s.io/controller-runtime/pkg/cache"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/handler"
	"sigs.k8s.io/controller-runtime/pkg/predicate"
	"sigs.k8s.io/controller-runtime/pkg/reconcile"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// reasonAPIServerEndpointsUnavailable is the Ready=False reason while default/kubernetes lists no usable address.
const reasonAPIServerEndpointsUnavailable = "APIServerEndpointsUnavailable"

// errNoAPIServerEndpoints means the API server slice has no ready address on its https port.
var errNoAPIServerEndpoints = errors.New("the default/kubernetes EndpointSlice lists no ready address on port \"https\"")

// apiServerEndpoints are the API server addresses behind default/kubernetes, sorted and deduplicated.
type apiServerEndpoints []netip.AddrPort

// apiServerEndpointsFrom parses the slice: endpoints whose Ready condition is not false,
// on the port named "https". It returns errNoAPIServerEndpoints when no address remains.
func apiServerEndpointsFrom(s *discoveryv1.EndpointSlice) (apiServerEndpoints, error) {
	var out apiServerEndpoints
	for _, p := range s.Ports {
		if p.Name == nil || *p.Name != "https" || p.Port == nil {
			continue
		}
		for _, ep := range s.Endpoints {
			if ep.Conditions.Ready != nil && !*ep.Conditions.Ready {
				continue
			}
			for _, a := range ep.Addresses {
				addr, err := netip.ParseAddr(a)
				if err != nil {
					return nil, fmt.Errorf("parsing API server address %q: %w", a, err)
				}
				out = append(out, netip.AddrPortFrom(addr.Unmap(), uint16(*p.Port))) //nolint:gosec // port range is validated by the API server
			}
		}
	}
	slices.SortFunc(out, netip.AddrPort.Compare)
	out = slices.Compact(out)
	if len(out) == 0 {
		return nil, errNoAPIServerEndpoints
	}
	return out, nil
}

// apiServerEndpointsNow reads the default/kubernetes EndpointSlice.
func (r *Reconciler) apiServerEndpointsNow(ctx context.Context) (apiServerEndpoints, error) {
	s := &discoveryv1.EndpointSlice{}
	key := types.NamespacedName{Namespace: apiServerSliceNamespace, Name: apiServerSliceName}
	if err := r.Get(ctx, key, s); err != nil {
		return nil, fmt.Errorf("reading the API server EndpointSlice: %w", err)
	}
	return apiServerEndpointsFrom(s)
}

// allExtendedNamespaces maps a change of the API server slice to every ExtendedNamespace.
func (r *Reconciler) allExtendedNamespaces(ctx context.Context, _ client.Object) []reconcile.Request {
	list := &tlmv1alpha1.ExtendedNamespaceList{}
	if err := r.List(ctx, list); err != nil {
		return nil
	}
	reqs := make([]reconcile.Request, 0, len(list.Items))
	for i := range list.Items {
		reqs = append(reqs, reconcile.Request{NamespacedName: client.ObjectKeyFromObject(&list.Items[i])})
	}
	return reqs
}

// watchAPIServerSlice re-reconciles every ExtendedNamespace when the API server addresses change.
func (r *Reconciler) watchAPIServerSlice(b *ctrlbuilder.Builder) *ctrlbuilder.Builder {
	return b.Watches(&discoveryv1.EndpointSlice{},
		handler.EnqueueRequestsFromMapFunc(r.allExtendedNamespaces),
		ctrlbuilder.WithPredicates(predicate.NewPredicateFuncs(func(o client.Object) bool {
			return o.GetNamespace() == apiServerSliceNamespace && o.GetName() == apiServerSliceName
		})))
}

// CacheOptions narrows the cache so the operator only holds the API server's EndpointSlice.
func CacheOptions() cache.Options {
	return cache.Options{ByObject: map[client.Object]cache.ByObject{
		&discoveryv1.EndpointSlice{}: {
			Namespaces: map[string]cache.Config{apiServerSliceNamespace: {
				FieldSelector: fields.OneTermEqualSelector("metadata.name", apiServerSliceName),
			}},
		},
	}}
}

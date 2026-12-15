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

package admission

import (
	"context"
	"slices"
	"strings"

	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// SubdomainIndex is the cache field index of Tenants by spec.subdomain.
const SubdomainIndex = "spec.subdomain"

// IndexSubdomain registers SubdomainIndex. The webhook and the reconciler share one cache, so
// main registers it once for both.
func IndexSubdomain(ctx context.Context, idx client.FieldIndexer) error {
	return idx.IndexField(ctx, &tlmv1alpha1.Tenant{}, SubdomainIndex, func(o client.Object) []string {
		return []string{o.(*tlmv1alpha1.Tenant).Spec.Subdomain}
	})
}

// SubdomainHolder returns the name of the claimant that holds the host (ADR 0001 decision 42): the
// oldest creationTimestamp, then the smallest name. Tenants being deleted still count, because
// their routes exist until garbage collection removes them. It returns "" for no claimants.
func SubdomainHolder(claimants []tlmv1alpha1.Tenant) string {
	if len(claimants) == 0 {
		return ""
	}
	holder := slices.MinFunc(claimants, func(a, b tlmv1alpha1.Tenant) int {
		if !a.CreationTimestamp.Equal(&b.CreationTimestamp) {
			if a.CreationTimestamp.Before(&b.CreationTimestamp) {
				return -1
			}
			return 1
		}
		return strings.Compare(a.Name, b.Name)
	})
	return holder.Name
}

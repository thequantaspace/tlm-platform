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
	"fmt"

	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"sigs.k8s.io/controller-runtime/pkg/client"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// pruneChildren deletes the child CRs this Tenant controls whose blueprint no longer applies, or
// whose blueprint now targets another group or kind. A version change keeps the object: the API
// server serves the same object at every version. The child of an applicable blueprint whose target
// didn't resolve in this reconcile is kept, so a typo or an unserved kind never deletes a release.
// kinds is every kind to look in; targets maps the applicable blueprints that resolved to their
// target. It returns the kinds that still hold children. Watched kinds list from the cache; the
// others, whose blueprints are gone, list live.
func (r *Reconciler) pruneChildren(ctx context.Context, t *tlmv1alpha1.Tenant, kinds map[schema.GroupVersionKind]bool,
	applicable map[string]bool, targets map[string]schema.GroupVersionKind) (map[schema.GroupVersionKind]bool, error) {
	remaining := map[schema.GroupVersionKind]bool{}
	for gvk := range kinds {
		items, err := r.listOwned(ctx, t, gvk)
		if meta.IsNoMatchError(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for i := range items {
			item := &items[i]
			if !metav1.IsControlledBy(item, t) {
				continue
			}
			bp := item.GetLabels()[labelService]
			if keep, record := keepChild(bp, gvk, applicable, targets); keep {
				if record {
					remaining[gvk] = true
				}
				continue
			}
			if err := r.Delete(ctx, item, client.PropagationPolicy(metav1.DeletePropagationBackground)); client.IgnoreNotFound(err) != nil {
				return nil, fmt.Errorf("pruning %s %s/%s: %w", gvk.Kind, item.GetNamespace(), item.GetName(), err)
			}
			logf.FromContext(ctx).Info("pruned child", "blueprint", bp, "kind", gvk.Kind, "name", item.GetName())
		}
	}
	return remaining, nil
}

// keepChild decides for a child of blueprint bp listed under gvk. record says whether gvk stays in
// the child-kinds annotation: an older version of the current target is dropped from it.
func keepChild(bp string, gvk schema.GroupVersionKind, applicable map[string]bool, targets map[string]schema.GroupVersionKind) (keep, record bool) {
	if !applicable[bp] {
		return false, false
	}
	target, resolved := targets[bp]
	switch {
	case !resolved:
		return true, true
	case target.GroupKind() != gvk.GroupKind():
		return false, false
	}
	return true, target.Version == gvk.Version
}

func (r *Reconciler) listOwned(ctx context.Context, t *tlmv1alpha1.Tenant, gvk schema.GroupVersionKind) ([]unstructured.Unstructured, error) {
	list := &unstructured.UnstructuredList{}
	list.SetGroupVersionKind(gvk.GroupVersion().WithKind(gvk.Kind + "List"))
	ctx, cancel := context.WithTimeout(ctx, cacheReadTimeout)
	defer cancel()
	reader := r.APIReader
	if r.watches.watching(gvk) {
		reader = r.Client
	}
	err := reader.List(ctx, list, client.InNamespace(tenantNamespace(t.Name)), client.MatchingLabelsSelector{Selector: ownedSelector(t.Name)})
	return list.Items, err
}

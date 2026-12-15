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
	"maps"
	"slices"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

// recordedKinds reads the child-kinds annotation of the Tenant's ExtendedNamespace. We read it live:
// a cached copy that lags our last apply could miss a kind, and its children would never be pruned.
func (r *Reconciler) recordedKinds(ctx context.Context, t *tlmv1alpha1.Tenant) (map[schema.GroupVersionKind]bool, *tlmv1alpha1.ExtendedNamespace, error) {
	en := &tlmv1alpha1.ExtendedNamespace{}
	switch err := r.APIReader.Get(ctx, types.NamespacedName{Name: t.Name}, en); {
	case apierrors.IsNotFound(err):
		return map[schema.GroupVersionKind]bool{}, nil, nil
	case err != nil:
		return nil, nil, err
	}
	return parseKinds(en.Annotations[annotationChildKinds]), en, nil
}

// applyExtendedNamespace applies the Tenant's ExtendedNamespace and returns NamespaceReady, and
// whether its Ready condition is for an older generation: only our own spec changes cause that.
// It refuses to apply over an ExtendedNamespace another owner controls.
func (r *Reconciler) applyExtendedNamespace(ctx context.Context, t *tlmv1alpha1.Tenant, existing *tlmv1alpha1.ExtendedNamespace,
	want namespaceSpec, kinds map[schema.GroupVersionKind]bool) (metav1.Condition, bool, error) {
	condType := tlmv1alpha1.TenantConditionNamespaceReady
	if existing != nil && !metav1.IsControlledBy(existing, t) {
		return rollup.Condition(condType, false, rollup.ReasonNamespaceConflict,
			fmt.Sprintf("ExtendedNamespace %s exists and is not controlled by this Tenant", t.Name), t.Generation), false, nil
	}

	u := &unstructured.Unstructured{Object: map[string]any{"spec": want.unstructured(t)}}
	u.SetGroupVersionKind(tlmv1alpha1.GroupVersion.WithKind("ExtendedNamespace"))
	u.SetName(t.Name)
	u.SetLabels(tenantLabels(t.Name))
	u.SetAnnotations(map[string]string{annotationChildKinds: formatKinds(kinds)})
	u.SetOwnerReferences([]metav1.OwnerReference{ownerRef(t)})

	if err := r.Apply(ctx, client.ApplyConfigurationFromUnstructured(u), client.FieldOwner(FieldOwner), client.ForceOwnership); err != nil {
		return rollup.Condition(condType, false, rollup.ReasonApplyFailed,
			fmt.Sprintf("applying ExtendedNamespace %s: %v", t.Name, err), t.Generation), false, fmt.Errorf("applying ExtendedNamespace: %w", err)
	}
	en := &tlmv1alpha1.ExtendedNamespace{}
	if err := runtime.DefaultUnstructuredConverter.FromUnstructured(u.Object, en); err != nil {
		return metav1.Condition{}, false, fmt.Errorf("reading the applied ExtendedNamespace: %w", err)
	}
	ready := meta.FindStatusCondition(en.Status.Conditions, tlmv1alpha1.ExtendedNamespaceConditionReady)
	stale := ready != nil && ready.ObservedGeneration < en.Generation
	return rollup.NamespaceCondition(t.Name, en, t.Generation), stale, nil
}

// namespaceSpec is the part of the ExtendedNamespace spec that comes from the applicable blueprints.
type namespaceSpec struct {
	services   []string
	mailEgress []string
	// hookPorts maps a service to the sorted ports of its onboarding hooks.
	hookPorts map[string][]int32
}

// unstructured renders the spec with sorted lists, leaving out empty optional ones, so the applied
// object is the same on every reconcile and an emptied list is removed.
func (s namespaceSpec) unstructured(t *tlmv1alpha1.Tenant) map[string]any {
	spec := map[string]any{
		"tenantName": t.Name,
		"plan":       string(t.Spec.Plan),
		"services":   stringList(s.services),
	}
	if len(s.mailEgress) > 0 {
		spec["mailEgress"] = stringList(s.mailEgress)
	}
	if len(s.hookPorts) > 0 {
		access := make([]any, 0, len(s.hookPorts))
		for _, svc := range slices.Sorted(maps.Keys(s.hookPorts)) {
			ports := make([]any, 0, len(s.hookPorts[svc]))
			for _, p := range s.hookPorts[svc] {
				ports = append(ports, int64(p))
			}
			access = append(access, map[string]any{"service": svc, "ports": ports})
		}
		spec["operatorAccess"] = access
	}
	return spec
}

func stringList(in []string) []any {
	out := make([]any, 0, len(in))
	for _, s := range slices.Sorted(slices.Values(in)) {
		out = append(out, s)
	}
	return out
}

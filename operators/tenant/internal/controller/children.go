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
	"time"

	"k8s.io/apimachinery/pkg/api/equality"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// desiredChild is the child CR of blueprint bp: named after the blueprint (the chart contract).
func desiredChild(t *tlmv1alpha1.Tenant, bp string, gvk schema.GroupVersionKind, spec map[string]any) *unstructured.Unstructured {
	u := &unstructured.Unstructured{Object: map[string]any{"spec": spec}}
	u.SetGroupVersionKind(gvk)
	u.SetNamespace(tenantNamespace(t.Name))
	u.SetName(bp)
	u.SetLabels(serviceLabels(t.Name, bp))
	u.SetOwnerReferences([]metav1.OwnerReference{ownerRef(t)})
	return u
}

// cacheReadTimeout bounds a read that starts an informer: a kind the operator may not list (a missing
// child-kind grant) would otherwise block the reconcile until the informer syncs.
const cacheReadTimeout = 30 * time.Second

// getObject reads obj from the cache; it returns false when it doesn't exist.
func (r *Reconciler) getObject(ctx context.Context, gvk schema.GroupVersionKind, ns, name string) (*unstructured.Unstructured, bool, error) {
	ctx, cancel := context.WithTimeout(ctx, cacheReadTimeout)
	defer cancel()
	u := &unstructured.Unstructured{}
	u.SetGroupVersionKind(gvk)
	switch err := r.Get(ctx, types.NamespacedName{Namespace: ns, Name: name}, u); {
	case apierrors.IsNotFound(err):
		return nil, false, nil
	case err != nil:
		return nil, false, err
	}
	return u, true, nil
}

// patchChild server-side applies the child with strict field validation. The Apply patch type is
// the only path that carries fieldValidation, so we keep it despite the deprecation.
func (r *Reconciler) patchChild(ctx context.Context, u *unstructured.Unstructured, opts ...client.PatchOption) error {
	opts = append(opts, client.FieldOwner(FieldOwner), client.ForceOwnership, client.FieldValidation("Strict"))
	return r.Patch(ctx, u, client.Apply, opts...) //nolint:staticcheck // Client.Apply has no fieldValidation; the chart contract requires Strict
}

// specDiffers reports whether applying desired would change the spec of existing, through a dry run.
func (r *Reconciler) specDiffers(ctx context.Context, desired, existing *unstructured.Unstructured) (bool, error) {
	dry := desired.DeepCopy()
	if err := r.patchChild(ctx, dry, client.DryRunAll); err != nil {
		return false, err
	}
	return !equality.Semantic.DeepEqual(dry.Object["spec"], existing.Object["spec"]), nil
}

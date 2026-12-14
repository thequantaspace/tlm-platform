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

	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"
	logf "sigs.k8s.io/controller-runtime/pkg/log"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

func certificateList() *unstructured.UnstructuredList {
	l := &unstructured.UnstructuredList{}
	l.SetGroupVersionKind(certificateGVK.GroupVersion().WithKind(certificateGVK.Kind + "List"))
	return l
}

// prune deletes the per-service children of services that are no longer in the spec,
// and the optional NetworkPolicies whose lists are empty.
func (r *Reconciler) prune(ctx context.Context, en *tlmv1alpha1.ExtendedNamespace) error {
	keep := serviceSet(en.Spec.Services)
	selector := labels.SelectorFromSet(labels.Set{labelManagedBy: fieldOwner})
	hasService, err := labels.NewRequirement(labelService, "exists", nil)
	if err != nil {
		return err
	}
	selector = selector.Add(*hasService)

	lists := []struct {
		kind string
		list client.ObjectList
	}{
		{"ServiceAccount", &corev1.ServiceAccountList{}},
		{"Role", &rbacv1.RoleList{}},
		{"RoleBinding", &rbacv1.RoleBindingList{}},
		{certificateGVK.Kind, certificateList()},
	}
	for _, l := range lists {
		list := l.list
		err := r.List(ctx, list, client.InNamespace(tenantNamespace(en.Spec.TenantName)), client.MatchingLabelsSelector{Selector: selector})
		if err != nil {
			return fmt.Errorf("listing children to prune: %w", err)
		}
		items, err := meta.ExtractList(list)
		if err != nil {
			return err
		}
		for _, item := range items {
			obj, ok := item.(client.Object)
			if !ok {
				continue
			}
			if _, wanted := keep[obj.GetLabels()[labelService]]; wanted || !metav1.IsControlledBy(obj, en) {
				continue
			}
			if err := r.Delete(ctx, obj); client.IgnoreNotFound(err) != nil {
				return fmt.Errorf("pruning %T %s: %w", obj, obj.GetName(), err)
			} else if err == nil {
				logf.FromContext(ctx).Info("pruned child", "kind", l.kind, "name", obj.GetName(), "service", obj.GetLabels()[labelService])
			}
		}
	}
	return r.pruneOptionalPolicies(ctx, en)
}

// pruneOptionalPolicies deletes, by name, each optional NetworkPolicy whose list in the spec is empty.
func (r *Reconciler) pruneOptionalPolicies(ctx context.Context, en *tlmv1alpha1.ExtendedNamespace) error {
	unwanted := map[string]bool{
		policyFromTenantOperator: len(en.Spec.OperatorAccess) == 0,
		policyEgressMail:         len(en.Spec.MailEgress) == 0,
	}
	for name, drop := range unwanted {
		if !drop {
			continue
		}
		np := &networkingv1.NetworkPolicy{}
		err := r.Get(ctx, types.NamespacedName{Namespace: tenantNamespace(en.Spec.TenantName), Name: name}, np)
		if apierrors.IsNotFound(err) {
			continue
		}
		if err != nil {
			return fmt.Errorf("reading NetworkPolicy %s: %w", name, err)
		}
		if !metav1.IsControlledBy(np, en) {
			continue
		}
		if err := r.Delete(ctx, np); client.IgnoreNotFound(err) != nil {
			return fmt.Errorf("pruning NetworkPolicy %s: %w", name, err)
		} else if err == nil {
			logf.FromContext(ctx).Info("pruned child", "kind", "NetworkPolicy", "name", name)
		}
	}
	return nil
}

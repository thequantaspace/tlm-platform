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
	"slices"
	"strings"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"
	"k8s.io/apimachinery/pkg/runtime/schema"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	// FieldOwner is the server-side apply field manager and the managed-by label value.
	FieldOwner = "tlm-tenant-operator"

	namespacePrefix = "tenant-"

	labelManagedBy = "app.kubernetes.io/managed-by"
	labelTenant    = "tlm.quantaspace.com/tenant"
	labelService   = "tlm.quantaspace.com/service"

	// annotationChildKinds on the ExtendedNamespace records every child kind we may have created,
	// so a restart can still prune a kind whose blueprint is gone.
	annotationChildKinds = "tlm.quantaspace.com/child-kinds"
)

func tenantNamespace(tenant string) string { return namespacePrefix + tenant }

// tenantFromNamespace maps tenant-<t> to <t>.
func tenantFromNamespace(ns string) (string, bool) {
	t, ok := strings.CutPrefix(ns, namespacePrefix)
	return t, ok && t != ""
}

func ownerRef(t *tlmv1alpha1.Tenant) metav1.OwnerReference {
	return metav1.OwnerReference{
		APIVersion:         tlmv1alpha1.GroupVersion.String(),
		Kind:               "Tenant",
		Name:               t.Name,
		UID:                t.UID,
		Controller:         new(true),
		BlockOwnerDeletion: new(true),
	}
}

func tenantLabels(tenant string) map[string]string {
	return map[string]string{labelManagedBy: FieldOwner, labelTenant: tenant}
}

func serviceLabels(tenant, service string) map[string]string {
	l := tenantLabels(tenant)
	l[labelService] = service
	return l
}

func ownedSelector(tenant string) labels.Selector {
	return labels.SelectorFromSet(tenantLabels(tenant))
}

// formatKinds and parseKinds encode the child-kinds annotation: sorted "<apiVersion>/<Kind>", comma-separated.
func formatKinds(kinds map[schema.GroupVersionKind]bool) string {
	out := make([]string, 0, len(kinds))
	for gvk := range kinds {
		out = append(out, gvk.GroupVersion().String()+"/"+gvk.Kind)
	}
	slices.Sort(out)
	return strings.Join(out, ",")
}

func parseKinds(s string) map[schema.GroupVersionKind]bool {
	out := map[schema.GroupVersionKind]bool{}
	for item := range strings.SplitSeq(s, ",") {
		i := strings.LastIndex(item, "/")
		if i <= 0 || i == len(item)-1 {
			continue
		}
		gv, err := schema.ParseGroupVersion(item[:i])
		if err != nil {
			continue
		}
		out[gv.WithKind(item[i+1:])] = true
	}
	return out
}

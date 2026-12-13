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

// Package blueprint resolves the ServiceBlueprint catalog for a Tenant: which blueprints apply,
// the child spec each valueMapping gives (ADR 0001 decision 13) and the dependsOn order.
package blueprint

import (
	"fmt"
	"slices"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// Applies reports whether bp runs for t: the plan is eligible, the feature is enabled and the
// tenantSelector matches. An invalid tenantSelector returns true with the error, so the caller
// reports it instead of hiding the blueprint.
func Applies(bp *tlmv1alpha1.ServiceBlueprint, t *tlmv1alpha1.Tenant) (bool, error) {
	if !slices.Contains(bp.Spec.Eligibility.Plans, t.Spec.Plan) {
		return false, nil
	}
	if !Enabled(bp.Name, bp.Spec.DefaultEnablement, t.Spec.Features) {
		return false, nil
	}
	if bp.Spec.Eligibility.TenantSelector == nil {
		return true, nil
	}
	sel, err := metav1.LabelSelectorAsSelector(bp.Spec.Eligibility.TenantSelector)
	if err != nil {
		return true, fmt.Errorf("invalid tenantSelector: %w", err)
	}
	return sel.Matches(labels.Set(t.Labels)), nil
}

// Enabled is features.<name>.enabled: the tenant's own setting, else true when def is optOut.
func Enabled(name string, def tlmv1alpha1.DefaultEnablement, features map[string]tlmv1alpha1.FeatureSpec) bool {
	if f, ok := features[name]; ok && f.Enabled != nil {
		return *f.Enabled
	}
	return def == tlmv1alpha1.DefaultEnablementOptOut
}

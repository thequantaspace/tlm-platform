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

// Exclusion says why a blueprint doesn't apply to a Tenant; Included means it applies.
type Exclusion string

const (
	Included         Exclusion = ""
	PlanIneligible   Exclusion = "PlanIneligible"
	Disabled         Exclusion = "Disabled"   // features.<name>.enabled is false
	NotEnabled       Exclusion = "NotEnabled" // optIn and features.<name>.enabled is unset
	SelectorMismatch Exclusion = "SelectorMismatch"
	// NotRegistered is a dependsOn name with no ServiceBlueprint; Explain never returns it.
	NotRegistered Exclusion = "NotRegistered"
)

// Explain says whether bp runs for t, checking the plan, then enablement, then the tenantSelector.
// An invalid tenantSelector returns Included with the error, so the caller reports it instead of
// hiding the blueprint.
func Explain(bp *tlmv1alpha1.ServiceBlueprint, t *tlmv1alpha1.Tenant) (Exclusion, error) {
	if !PlanEligible(bp, t.Spec.Plan) {
		return PlanIneligible, nil
	}
	if !Enabled(bp.Name, bp.Spec.DefaultEnablement, t.Spec.Features) {
		if f, ok := t.Spec.Features[bp.Name]; ok && f.Enabled != nil {
			return Disabled, nil
		}
		return NotEnabled, nil
	}
	matches, err := SelectorMatches(bp, t.Labels)
	if err != nil {
		return Included, err
	}
	if !matches {
		return SelectorMismatch, nil
	}
	return Included, nil
}

// PlanEligible reports whether bp's eligibility lists plan.
func PlanEligible(bp *tlmv1alpha1.ServiceBlueprint, plan tlmv1alpha1.Plan) bool {
	return slices.Contains(bp.Spec.Eligibility.Plans, plan)
}

// SelectorMatches reports whether bp's tenantSelector matches a Tenant's labels. An invalid
// selector returns the error.
func SelectorMatches(bp *tlmv1alpha1.ServiceBlueprint, tenantLabels map[string]string) (bool, error) {
	sel, err := Selector(bp)
	if err != nil {
		return false, err
	}
	return sel.Matches(labels.Set(tenantLabels)), nil
}

// Applies reports whether bp runs for t; see Explain.
func Applies(bp *tlmv1alpha1.ServiceBlueprint, t *tlmv1alpha1.Tenant) (bool, error) {
	e, err := Explain(bp, t)
	return e == Included, err
}

// Selector parses bp's tenantSelector; a blueprint without one selects every Tenant.
func Selector(bp *tlmv1alpha1.ServiceBlueprint) (labels.Selector, error) {
	if bp.Spec.Eligibility.TenantSelector == nil {
		return labels.Everything(), nil
	}
	sel, err := metav1.LabelSelectorAsSelector(bp.Spec.Eligibility.TenantSelector)
	if err != nil {
		return nil, fmt.Errorf("invalid tenantSelector: %w", err)
	}
	return sel, nil
}

// Enabled is features.<name>.enabled: the tenant's own setting, else true when def is optOut.
func Enabled(name string, def tlmv1alpha1.DefaultEnablement, features map[string]tlmv1alpha1.FeatureSpec) bool {
	if f, ok := features[name]; ok && f.Enabled != nil {
		return *f.Enabled
	}
	return def == tlmv1alpha1.DefaultEnablementOptOut
}

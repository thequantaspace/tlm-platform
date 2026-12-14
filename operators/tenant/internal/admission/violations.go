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

// Package admission holds the pure admission rules for Tenants and ServiceBlueprints. It calls the
// same internal/blueprint functions as the reconciler, so admission and reconciliation agree.
package admission

import (
	"slices"

	"k8s.io/apimachinery/pkg/util/validation/field"
)

// Rule IDs. They are the reasons in the denial log line and the rule label of the denial counter.
const (
	RuleTenantEmail           = "T-email"
	RuleTenantFeatureUnknown  = "T-feature-unknown"
	RuleTenantFeaturePlan     = "T-feature-plan"
	RuleTenantFeatureSelector = "T-feature-selector"
	RuleTenantParamNone       = "T-param-none"
	RuleTenantParamUnknown    = "T-param-unknown"
	RuleTenantParamNull       = "T-param-null"
	RuleTenantParamType       = "T-param-type"
	RuleTenantParamMin        = "T-param-min"
	RuleTenantParamMax        = "T-param-max"
	RuleTenantDependency      = "T-dependency"
	RuleTenantSubdomainUnique = "T-subdomain-unique"
	RuleTenantAdminFrozen     = "T-admin-frozen"

	RuleBlueprintSelector           = "B-selector"
	RuleBlueprintValueMappingKey    = "B-vm-key"
	RuleBlueprintValueMappingClash  = "B-vm-collision"
	RuleBlueprintValueMappingRef    = "B-vm-ref"
	RuleBlueprintValueMappingParam  = "B-vm-own-param"
	RuleBlueprintParamDefaultNeeded = "B-param-default-needed"
	RuleBlueprintParamDefault       = "B-param-default"
	RuleBlueprintPath               = "B-path"
	RuleBlueprintPathRegex          = "B-path-regex"
	RuleBlueprintSetupPath          = "B-onboarding-setup-path"
	RuleBlueprintReservedName       = "B-reserved-name"
	RuleBlueprintGeneratedSecret    = "B-generated-secret-name"
)

// Violation is one broken rule.
type Violation struct {
	Rule string
	Err  *field.Error
}

// Violations come in rule order, and in field-path order within a rule.
type Violations []Violation

// Errors returns the field errors, in order.
func (vs Violations) Errors() field.ErrorList {
	out := make(field.ErrorList, 0, len(vs))
	for _, v := range vs {
		out = append(out, v.Err)
	}
	return out
}

// Rules returns the distinct rule IDs, in order of first appearance.
func (vs Violations) Rules() []string {
	var out []string
	for _, v := range vs {
		if !slices.Contains(out, v.Rule) {
			out = append(out, v.Rule)
		}
	}
	return out
}

// Ratchet drops each new violation whose full error text the old object already had, so a catalog
// change doesn't freeze the Tenants it broke. A changed value changes the text, so it stays.
func Ratchet(newVs, oldVs Violations) Violations {
	seen := make(map[string]bool, len(oldVs))
	for _, v := range oldVs {
		seen[v.Err.Error()] = true
	}
	var out Violations
	for _, v := range newVs {
		if !seen[v.Err.Error()] {
			out = append(out, v)
		}
	}
	return out
}

// add appends errs under rule, sorted by field path.
func (vs *Violations) add(rule string, errs ...*field.Error) {
	slices.SortStableFunc(errs, func(a, b *field.Error) int {
		switch {
		case a.Field < b.Field:
			return -1
		case a.Field > b.Field:
			return 1
		}
		return 0
	})
	for _, e := range errs {
		*vs = append(*vs, Violation{Rule: rule, Err: e})
	}
}

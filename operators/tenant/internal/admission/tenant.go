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
	"fmt"
	"maps"
	"net/mail"
	"slices"
	"strings"

	"k8s.io/apimachinery/pkg/util/validation"
	"k8s.io/apimachinery/pkg/util/validation/field"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/blueprint"
)

var featuresPath = field.NewPath("spec", "features")

// ValidateTenant checks t against the catalog: every rule except subdomain uniqueness, which needs
// the other Tenants (see SubdomainUnique).
func ValidateTenant(t *tlmv1alpha1.Tenant, catalog map[string]*tlmv1alpha1.ServiceBlueprint) Violations {
	var vs Violations
	if !validEmail(t.Spec.Admin.Email) {
		vs.add(RuleTenantEmail, field.Invalid(field.NewPath("spec", "admin", "email"), field.OmitValueType{},
			"must be a plain address local@domain, where local is a dot-atom and domain is a DNS name"))
	}
	var unknown, plan, selector field.ErrorList
	params := map[string]field.ErrorList{}
	for _, key := range slices.Sorted(maps.Keys(t.Spec.Features)) {
		path := featuresPath.Key(key)
		bp, ok := catalog[key]
		if !ok {
			unknown = append(unknown, field.Invalid(path, key, "no ServiceBlueprint has this name"))
			continue
		}
		f := t.Spec.Features[key]
		for _, e := range blueprint.CheckParameters(path.Child("parameters"), bp, f.Parameters) {
			params[paramRules[e.Origin]] = append(params[paramRules[e.Origin]], e)
		}
		if !blueprint.Enabled(key, bp.Spec.DefaultEnablement, t.Spec.Features) {
			continue
		}
		if f.Enabled != nil {
			path = path.Child("enabled")
		}
		if !blueprint.PlanEligible(bp, t.Spec.Plan) {
			plan = append(plan, field.Forbidden(path, fmt.Sprintf("ServiceBlueprint %s is not available on plan %s (eligible plans: %s)",
				key, t.Spec.Plan, joinSorted(bp.Spec.Eligibility.Plans))))
		}
		if matches, err := blueprint.SelectorMatches(bp, t.Labels); err == nil && !matches {
			sel, _ := blueprint.Selector(bp)
			selector = append(selector, field.Forbidden(path, fmt.Sprintf("ServiceBlueprint %s applies only to Tenants whose labels match %s", key, sel)))
		}
	}
	vs.add(RuleTenantFeatureUnknown, unknown...)
	vs.add(RuleTenantFeaturePlan, plan...)
	vs.add(RuleTenantFeatureSelector, selector...)
	for _, rule := range []string{RuleTenantParamNone, RuleTenantParamUnknown, RuleTenantParamNull,
		RuleTenantParamType, RuleTenantParamMin, RuleTenantParamMax} {
		vs.add(rule, params[rule]...)
	}
	vs.add(RuleTenantDependency, dependencyErrors(t, catalog)...)
	return vs
}

// paramRules maps the Origin that blueprint.CheckParameters sets on each error to its rule ID.
var paramRules = map[string]string{
	blueprint.OriginNoParameters:     RuleTenantParamNone,
	blueprint.OriginUnknownParameter: RuleTenantParamUnknown,
	blueprint.OriginNull:             RuleTenantParamNull,
	blueprint.OriginType:             RuleTenantParamType,
	blueprint.OriginMinimum:          RuleTenantParamMin,
	blueprint.OriginMaximum:          RuleTenantParamMax,
}

// validEmail accepts a bare addr-spec whose local part is a dot-atom and whose domain is a DNS name.
func validEmail(e string) bool {
	addr, err := mail.ParseAddress(e)
	if err != nil || addr.Name != "" || addr.Address != e {
		return false
	}
	domain := strings.ToLower(e[strings.LastIndex(e, "@")+1:])
	return len(validation.IsDNS1123Subdomain(domain)) == 0
}

// dependencyErrors applies ADR 0001 decision 4 and its extension to every cause a Tenant controls:
// no applicable blueprint may depend on one that doesn't apply because of the Tenant's own spec.
// A missing name, a cycle or an invalid selector is the catalog's fault; the reconciler reports it.
func dependencyErrors(t *tlmv1alpha1.Tenant, catalog map[string]*tlmv1alpha1.ServiceBlueprint) field.ErrorList {
	res := blueprint.Resolve(catalog, t)
	type group struct {
		dependency string
		cause      blueprint.Exclusion
		dependents []string
	}
	var groups []*group
	for _, u := range res.Unmet {
		if res.InvalidSelector[u.Dependent] != nil {
			continue
		}
		if n := len(groups); n > 0 && groups[n-1].dependency == u.Dependency {
			groups[n-1].dependents = append(groups[n-1].dependents, u.Dependent)
			continue
		}
		groups = append(groups, &group{dependency: u.Dependency, cause: u.Cause, dependents: []string{u.Dependent}})
	}
	var errs field.ErrorList
	for _, g := range groups {
		d, by := g.dependency, strings.Join(g.dependents, ", ")
		applies := "which applies"
		if len(g.dependents) > 1 {
			applies = "which apply"
		}
		enabled := featuresPath.Key(d).Child("enabled")
		switch g.cause {
		case blueprint.Disabled:
			errs = append(errs, field.Forbidden(enabled,
				fmt.Sprintf("%s is required by %s, %s to this Tenant (ADR 0001 decision 4)", d, by, applies)))
		case blueprint.NotEnabled:
			errs = append(errs, field.Required(enabled,
				fmt.Sprintf("%s is optIn and is required by %s, %s to this Tenant; enable %s or disable %s", d, by, applies, d, by)))
		case blueprint.PlanIneligible:
			errs = append(errs, field.Invalid(field.NewPath("spec", "plan"), string(t.Spec.Plan),
				fmt.Sprintf("%s is not available on plan %s and is required by %s, %s to this Tenant", d, t.Spec.Plan, by, applies)))
		case blueprint.SelectorMismatch:
			sel, _ := blueprint.Selector(catalog[d])
			errs = append(errs, field.Forbidden(field.NewPath("metadata", "labels"),
				fmt.Sprintf("%s applies only to Tenants whose labels match %s and is required by %s, %s to this Tenant", d, sel, by, applies)))
		}
	}
	return errs
}

// SubdomainUnique denies a Tenant whose subdomain another Tenant already claims, including one
// being deleted. claimants are the Tenants with t's subdomain; t itself is ignored.
func SubdomainUnique(t *tlmv1alpha1.Tenant, claimants []tlmv1alpha1.Tenant) Violations {
	others := slices.DeleteFunc(slices.Clone(claimants), func(c tlmv1alpha1.Tenant) bool { return c.Name == t.Name })
	if len(others) == 0 {
		return nil
	}
	var vs Violations
	vs.add(RuleTenantSubdomainUnique, field.Invalid(field.NewPath("spec", "subdomain"), t.Spec.Subdomain,
		"already used by Tenant "+SubdomainHolder(others)))
	return vs
}

func joinSorted(plans []tlmv1alpha1.Plan) string {
	s := make([]string, 0, len(plans))
	for _, p := range plans {
		s = append(s, string(p))
	}
	slices.Sort(s)
	return strings.Join(s, ", ")
}

// AdminFrozen denies a change to spec.admin once the admin was provisioned from it: TLM can't change
// an app's user. The old object can't break this rule, so it needs no ratcheting.
func AdminFrozen(oldT, newT *tlmv1alpha1.Tenant) Violations {
	if !oldT.Status.AdminProvisioned || oldT.Spec.Admin == newT.Spec.Admin {
		return nil
	}
	var vs Violations
	vs.add(RuleTenantAdminFrozen, field.Forbidden(field.NewPath("spec", "admin"),
		"the admin was provisioned from these values and can't change; contact the tenant's admin to change their profile"))
	return vs
}

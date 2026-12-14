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
	"encoding/json"
	"fmt"
	"maps"
	"regexp"
	"slices"
	"strings"
	"unicode"

	"k8s.io/apimachinery/pkg/util/validation/field"
	"sigs.k8s.io/controller-runtime/pkg/webhook/admission"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/blueprint"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
)

var (
	// blueprintName is the ADR 0001 decision 41 pattern, which the CRD enforces on metadata.name.
	blueprintName   = regexp.MustCompile(`^[a-z][a-z0-9]*(-[a-z][a-z0-9]*)*$`)
	valueMappingKey = regexp.MustCompile(`^[A-Za-z0-9_-]+(\.[A-Za-z0-9_-]+)*$`)
)

// ValidateBlueprint checks the rules of a ServiceBlueprint that the CRD schema can't express.
// plans is the operator's plan table and catalog the registered blueprints; both only add warnings.
func ValidateBlueprint(bp *tlmv1alpha1.ServiceBlueprint, plans config.Plans,
	catalog map[string]*tlmv1alpha1.ServiceBlueprint) (Violations, admission.Warnings) {
	mapping, warnings := checkValueMapping(bp, plans, catalog)
	vs := checkReservedNames(bp)
	vs = append(vs, checkSelector(bp)...)
	vs = append(vs, mapping...)
	vs = append(vs, checkParameterDefaults(bp)...)
	vs = append(vs, checkPaths(bp)...)
	return append(vs, checkSetupPath(bp)...), warnings
}

// checkReservedNames repeats the CRD's CEL rules on names, so a CRD applied without them still
// can't admit a blueprint whose certificate would carry a TLM or platform name.
func checkReservedNames(bp *tlmv1alpha1.ServiceBlueprint) Violations {
	var vs Violations
	if tlmv1alpha1.IsReservedServiceName(bp.Name) {
		vs.add(RuleBlueprintReservedName, field.Invalid(field.NewPath("metadata", "name"), bp.Name,
			"is reserved: names starting with tlm-, default and otel-collector are already used by TLM and every tenant namespace"))
	}
	for i, s := range bp.Spec.GeneratedSecrets {
		if strings.HasPrefix(s.Name, tlmv1alpha1.ReservedNamePrefix) || strings.HasSuffix(s.Name, "-tls") {
			vs.add(RuleBlueprintGeneratedSecret, field.Invalid(field.NewPath("spec", "generatedSecrets").Index(i).Child("name"), s.Name,
				"must not start with tlm- or end in -tls: TLM and the blueprint's certificates use those Secret names"))
		}
	}
	return vs
}

// checkSetupPath requires the provisionAdmin setupPath to be one of the blueprint's Exact ingress
// paths: the setup link and the smoke check go through the tenant route.
func checkSetupPath(bp *tlmv1alpha1.ServiceBlueprint) Violations {
	if bp.Spec.Onboarding == nil || bp.Spec.Onboarding.ProvisionAdmin == nil {
		return nil
	}
	setup := bp.Spec.Onboarding.ProvisionAdmin.SetupPath
	for _, in := range bp.Spec.Ingress {
		if in.PathType == tlmv1alpha1.IngressPathTypeExact && in.Path == setup {
			return nil
		}
	}
	var vs Violations
	vs.add(RuleBlueprintSetupPath, field.Invalid(field.NewPath("spec", "onboarding", "provisionAdmin", "setupPath"), setup,
		"must be one of this blueprint's Exact ingress paths, because the setup link goes through the tenant route"))
	return vs
}

// checkSelector parses the tenantSelector the way blueprint.Explain does.
func checkSelector(bp *tlmv1alpha1.ServiceBlueprint) Violations {
	var vs Violations
	if _, err := blueprint.Selector(bp); err != nil {
		raw, _ := json.Marshal(bp.Spec.Eligibility.TenantSelector)
		vs.add(RuleBlueprintSelector, field.Invalid(field.NewPath("spec", "eligibility", "tenantSelector"), string(raw), err.Error()))
	}
	return vs
}

func checkValueMapping(bp *tlmv1alpha1.ServiceBlueprint, plans config.Plans,
	catalog map[string]*tlmv1alpha1.ServiceBlueprint) (Violations, admission.Warnings) {
	var keyErrs, clashErrs, refErrs, paramErrs field.ErrorList
	var warnings admission.Warnings
	keys := slices.Sorted(maps.Keys(bp.Spec.ValueMapping))
	base := field.NewPath("spec", "valueMapping")
	for i, key := range keys {
		path := base.Key(key)
		if !valueMappingKey.MatchString(key) {
			keyErrs = append(keyErrs, field.Invalid(path, key, "must be dot-separated names with no empty segment"))
		}
		if other, bad := blueprint.KeyCollision(key, keys[:i]); bad {
			clashErrs = append(clashErrs, field.Invalid(path, key, fmt.Sprintf("collides with key %q", other)))
		}
		v := bp.Spec.ValueMapping[key]
		if !blueprint.IsReference(v) {
			continue
		}
		ref, err := blueprint.ParseReference(v)
		if err != nil {
			refErrs = append(refErrs, field.Invalid(path, v, err.Error()))
			continue
		}
		switch {
		case ref.Kind == blueprint.RefPlan && !inAnyPlan(plans, ref.Key):
			warnings = append(warnings, fmt.Sprintf("valueMapping[%s]: plan key %s is not in the tenant operator's plan table; "+
				"Tenants get ValueMappingFailed until it is added", key, ref.Key))
		case ref.Feature == "":
		case !blueprintName.MatchString(ref.Feature):
			refErrs = append(refErrs, field.Invalid(path, v,
				fmt.Sprintf("%s is not a ServiceBlueprint name (ADR 0001 decision 41)", ref.Feature)))
		case ref.Feature == bp.Name:
			if _, ok := bp.Spec.Parameters[ref.Parameter]; ref.Kind == blueprint.RefFeatureParameter && !ok {
				paramErrs = append(paramErrs, field.Invalid(path, v,
					fmt.Sprintf("parameter %s is not declared in spec.parameters", ref.Parameter)))
			}
		case catalog[ref.Feature] == nil:
			warnings = append(warnings, fmt.Sprintf("valueMapping[%s]: features.%s names no registered ServiceBlueprint", key, ref.Feature))
		}
	}
	var vs Violations
	vs.add(RuleBlueprintValueMappingKey, keyErrs...)
	vs.add(RuleBlueprintValueMappingClash, clashErrs...)
	vs.add(RuleBlueprintValueMappingRef, refErrs...)
	vs.add(RuleBlueprintValueMappingParam, paramErrs...)
	return vs, warnings
}

func inAnyPlan(plans config.Plans, key string) bool {
	for _, values := range plans {
		if _, ok := values[key]; ok {
			return true
		}
	}
	return false
}

// checkParameterDefaults requires a default for every parameter the blueprint's own valueMapping
// reads, and checks every default against its parameter's type and bounds.
func checkParameterDefaults(bp *tlmv1alpha1.ServiceBlueprint) Violations {
	referenced := map[string]bool{}
	for _, v := range bp.Spec.ValueMapping {
		if !blueprint.IsReference(v) {
			continue
		}
		if ref, err := blueprint.ParseReference(v); err == nil && ref.Kind == blueprint.RefFeatureParameter && ref.Feature == bp.Name {
			referenced[ref.Parameter] = true
		}
	}
	var needed, invalid field.ErrorList
	for _, name := range slices.Sorted(maps.Keys(bp.Spec.Parameters)) {
		spec := bp.Spec.Parameters[name]
		path := field.NewPath("spec", "parameters").Key(name).Child("default")
		if spec.Default == nil || len(spec.Default.Raw) == 0 {
			if referenced[name] {
				needed = append(needed, field.Required(path, "valueMapping references this parameter, so Tenants that omit it need a default"))
			}
			continue
		}
		v, err := blueprint.DecodeJSON(spec.Default.Raw)
		if err != nil {
			invalid = append(invalid, field.Invalid(path, field.OmitValueType{}, "must be JSON"))
			continue
		}
		invalid = append(invalid, blueprint.CheckValue(path, spec, v)...)
	}
	var vs Violations
	vs.add(RuleBlueprintParamDefaultNeeded, needed...)
	vs.add(RuleBlueprintParamDefault, invalid...)
	return vs
}

// checkPaths applies the Gateway API HTTPRoute path rules to Exact and PathPrefix paths, and RE2
// compilation to RegularExpression paths, so the reconciler never writes a route the API refuses.
func checkPaths(bp *tlmv1alpha1.ServiceBlueprint) Violations {
	var pathErrs, regexErrs field.ErrorList
	for _, in := range bp.Spec.Ingress {
		path := field.NewPath("spec", "ingress").Key(in.Path).Child("path")
		if in.PathType == tlmv1alpha1.IngressPathTypeRegularExpression {
			if _, err := regexp.Compile(in.Path); err != nil {
				regexErrs = append(regexErrs, field.Invalid(path, in.Path, "not a valid RE2 expression: "+err.Error()))
			}
			continue
		}
		if problems := pathProblems(in.Path); len(problems) > 0 {
			pathErrs = append(pathErrs, field.Invalid(path, in.Path, strings.Join(problems, "; ")))
		}
	}
	var vs Violations
	vs.add(RuleBlueprintPath, pathErrs...)
	vs.add(RuleBlueprintPathRegex, regexErrs...)
	return vs
}

func pathProblems(p string) []string {
	var out []string
	if strings.Contains(p, "//") {
		out = append(out, "must not contain //")
	}
	if strings.Contains(p, "/./") || strings.Contains(p, "/../") || strings.HasSuffix(p, "/.") || strings.HasSuffix(p, "/..") {
		out = append(out, "must not contain a . or .. segment")
	}
	if strings.Contains(p, "%2f") || strings.Contains(p, "%2F") {
		out = append(out, "must not contain an encoded slash (%2f or %2F)")
	}
	if strings.Contains(p, "#") {
		out = append(out, "must not contain #")
	}
	if strings.ContainsFunc(p, unicode.IsSpace) {
		out = append(out, "must not contain whitespace")
	}
	return out
}

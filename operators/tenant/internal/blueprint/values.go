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

package blueprint

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"

	"k8s.io/apimachinery/pkg/runtime"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/config"
)

// ValueContext is what a valueMapping reference can read.
type ValueContext struct {
	TenantName string
	// PlanValues is the plan table row of the tenant's plan.
	PlanValues map[string]any
	Features   map[string]tlmv1alpha1.FeatureSpec
	// Blueprints is the whole catalog by name, for features.<x>.* lookups.
	Blueprints map[string]*tlmv1alpha1.ServiceBlueprint
}

var referencePrefixes = []string{"tenant.", "plan.", "features."}

// Values resolves bp.Spec.ValueMapping into the child spec. Keys are dotted paths, processed in
// sorted order. A value with a reference prefix is resolved and keeps its type; any other value is
// a literal string.
func Values(bp *tlmv1alpha1.ServiceBlueprint, vc ValueContext) (map[string]any, error) {
	keys := make([]string, 0, len(bp.Spec.ValueMapping))
	for k := range bp.Spec.ValueMapping {
		keys = append(keys, k)
	}
	slices.Sort(keys)

	spec := map[string]any{}
	for i, key := range keys {
		ref := bp.Spec.ValueMapping[key]
		var value any = ref
		if IsReference(ref) {
			v, err := resolve(ref, vc)
			if err != nil {
				return nil, fmt.Errorf("%s: %w", key, err)
			}
			value = v
		}
		if other, bad := KeyCollision(key, keys[:i]); bad {
			return nil, fmt.Errorf("key %q %w %q", key, errPathCollision, other)
		}
		setPath(spec, key, value)
	}
	return spec, nil
}

// IsReference reports whether a valueMapping value is a reference rather than a literal string.
func IsReference(v string) bool {
	for _, p := range referencePrefixes {
		if strings.HasPrefix(v, p) {
			return true
		}
	}
	return false
}

// RefKind is the kind of a valueMapping reference (ADR 0001 decision 13).
type RefKind int

const (
	RefTenantName RefKind = iota + 1
	RefPlan
	RefFeatureEnabled
	RefFeatureParameter
)

// Reference is a parsed valueMapping reference: tenant.name, plan.<Key>,
// features.<Feature>.enabled or features.<Feature>.parameters.<Parameter>.
type Reference struct {
	Kind                    RefKind
	Key, Feature, Parameter string
}

// ParseReference parses ref, which IsReference accepts, by the decision 13 grammar.
func ParseReference(ref string) (Reference, error) {
	parts := strings.Split(ref, ".")
	if slices.Contains(parts, "") {
		return Reference{}, fmt.Errorf("unknown reference %q", ref)
	}
	switch {
	case len(parts) == 2 && parts[0] == "tenant" && parts[1] == "name":
		return Reference{Kind: RefTenantName}, nil
	case len(parts) == 2 && parts[0] == "plan":
		return Reference{Kind: RefPlan, Key: parts[1]}, nil
	case len(parts) == 3 && parts[0] == "features" && parts[2] == "enabled":
		return Reference{Kind: RefFeatureEnabled, Feature: parts[1]}, nil
	case len(parts) == 4 && parts[0] == "features" && parts[2] == "parameters":
		return Reference{Kind: RefFeatureParameter, Feature: parts[1], Parameter: parts[3]}, nil
	}
	return Reference{}, fmt.Errorf("unknown reference %q", ref)
}

func resolve(ref string, vc ValueContext) (any, error) {
	r, err := ParseReference(ref)
	if err != nil {
		return nil, err
	}
	switch r.Kind {
	case RefTenantName:
		return vc.TenantName, nil
	case RefPlan:
		v, ok := vc.PlanValues[r.Key]
		if !ok {
			return nil, fmt.Errorf("plan has no key %q", r.Key)
		}
		return runtime.DeepCopyJSONValue(v), nil
	case RefFeatureEnabled:
		return featureEnabled(r.Feature, vc), nil
	default:
		return parameter(r.Feature, r.Parameter, vc)
	}
}

// featureEnabled uses the blueprint's defaultEnablement for a blueprint name, and false when unset otherwise.
func featureEnabled(name string, vc ValueContext) bool {
	if bp, ok := vc.Blueprints[name]; ok {
		return Enabled(name, bp.Spec.DefaultEnablement, vc.Features)
	}
	if f, ok := vc.Features[name]; ok && f.Enabled != nil {
		return *f.Enabled
	}
	return false
}

// parameter is the tenant's features.<feature>.parameters.<name>, else that blueprint's default.
func parameter(feature, name string, vc ValueContext) (any, error) {
	if f, ok := vc.Features[feature]; ok && f.Parameters != nil && len(f.Parameters.Raw) > 0 {
		given, err := decodeJSON(f.Parameters.Raw)
		if err != nil {
			return nil, fmt.Errorf("features.%s.parameters: %w", feature, err)
		}
		m, ok := given.(map[string]any)
		if !ok {
			return nil, fmt.Errorf("features.%s.parameters is not an object", feature)
		}
		if v, ok := m[name]; ok {
			return v, nil
		}
	}
	bp, ok := vc.Blueprints[feature]
	if !ok {
		return nil, fmt.Errorf("parameter %s.%s is not set and %q is not a blueprint", feature, name, feature)
	}
	p, ok := bp.Spec.Parameters[name]
	if !ok || p.Default == nil || len(p.Default.Raw) == 0 {
		return nil, fmt.Errorf("parameter %s.%s is not set and has no default", feature, name)
	}
	return decodeJSON(p.Default.Raw)
}

func decodeJSON(raw []byte) (any, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		return nil, err
	}
	return config.Normalize(v), nil
}

var errPathCollision = errors.New("collides with another key")

// KeyCollision reports whether key writes onto, into or over a key already written, and which.
func KeyCollision(key string, written []string) (string, bool) {
	for _, w := range written {
		if w == key || strings.HasPrefix(key, w+".") || strings.HasPrefix(w, key+".") {
			return w, true
		}
	}
	return "", false
}

// setPath sets spec[a][b]...=value for the dotted path a.b...; callers rule out collisions first.
func setPath(spec map[string]any, dotted string, value any) {
	parts := strings.Split(dotted, ".")
	m := spec
	for _, key := range parts[:len(parts)-1] {
		child, ok := m[key].(map[string]any)
		if !ok {
			child = map[string]any{}
			m[key] = child
		}
		m = child
	}
	m[parts[len(parts)-1]] = value
}

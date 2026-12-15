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
	"cmp"
	"fmt"
	"maps"
	"math"
	"slices"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	"k8s.io/apimachinery/pkg/util/validation/field"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// The Origin of every error CheckParameters and CheckValue return, so a caller can tell the
// problems apart without reading the message.
const (
	OriginNoParameters     = "noParameters"
	OriginUnknownParameter = "unknownParameter"
	OriginNull             = "notNull"
	OriginType             = "type"
	OriginMinimum          = "minimum"
	OriginMaximum          = "maximum"
)

// ParameterOrigins lists every origin above.
var ParameterOrigins = []string{OriginNoParameters, OriginUnknownParameter, OriginNull, OriginType, OriginMinimum, OriginMaximum}

// CheckParameters validates a Tenant's features.<bp>.parameters against bp.Spec.Parameters
// (ADR 0001 decision 5). path is spec.features[<bp>].parameters. Omitted parameters are fine,
// because the operator applies the blueprint's default.
func CheckParameters(path *field.Path, bp *tlmv1alpha1.ServiceBlueprint, params *apiextensionsv1.JSON) field.ErrorList {
	if params == nil || len(params.Raw) == 0 {
		return nil
	}
	given, err := decodeJSON(params.Raw)
	if err != nil {
		return field.ErrorList{field.Invalid(path, field.OmitValueType{}, "must be a JSON object").WithOrigin(OriginType)}
	}
	values, ok := given.(map[string]any)
	if !ok {
		return field.ErrorList{field.Invalid(path, given, "must be an object").WithOrigin(OriginType)}
	}
	if len(values) == 0 {
		return nil
	}
	if len(bp.Spec.Parameters) == 0 {
		return field.ErrorList{field.Forbidden(path, fmt.Sprintf("ServiceBlueprint %s declares no parameters", bp.Name)).WithOrigin(OriginNoParameters)}
	}
	declared := slices.Sorted(maps.Keys(bp.Spec.Parameters))
	var errs field.ErrorList
	for _, name := range slices.Sorted(maps.Keys(values)) {
		spec, ok := bp.Spec.Parameters[name]
		if !ok {
			errs = append(errs, field.NotSupported(path.Child(name), name, declared).WithOrigin(OriginUnknownParameter))
			continue
		}
		errs = append(errs, CheckValue(path.Child(name), spec, values[name])...)
	}
	return errs
}

// CheckValue checks one decoded JSON value (int64, float64, string, bool, nil, as decodeJSON gives)
// against spec's type and bounds. An integer is a whole number within int64, so 50.0 counts.
func CheckValue(path *field.Path, spec tlmv1alpha1.ParameterSpec, v any) field.ErrorList {
	if v == nil {
		return field.ErrorList{field.Invalid(path, nil, "must not be null").WithOrigin(OriginNull)}
	}
	switch spec.Type {
	case tlmv1alpha1.ParameterTypeString:
		if _, ok := v.(string); !ok {
			return field.ErrorList{field.Invalid(path, v, "must be a string").WithOrigin(OriginType)}
		}
	case tlmv1alpha1.ParameterTypeBoolean:
		if _, ok := v.(bool); !ok {
			return field.ErrorList{field.Invalid(path, v, "must be a boolean").WithOrigin(OriginType)}
		}
	case tlmv1alpha1.ParameterTypeInteger:
		n, ok := asInteger(v)
		if !ok {
			return field.ErrorList{field.Invalid(path, v, "must be an integer").WithOrigin(OriginType)}
		}
		return checkBounds(path, spec, v, func(b int64) int { return cmp.Compare(n, b) })
	case tlmv1alpha1.ParameterTypeNumber:
		f, ok := asNumber(v)
		if !ok {
			return field.ErrorList{field.Invalid(path, v, "must be a number").WithOrigin(OriginType)}
		}
		return checkBounds(path, spec, v, func(b int64) int { return cmp.Compare(f, float64(b)) })
	}
	return nil
}

// checkBounds compares v with the bounds; compare returns the sign of v minus a bound.
func checkBounds(path *field.Path, spec tlmv1alpha1.ParameterSpec, v any, compare func(int64) int) field.ErrorList {
	var errs field.ErrorList
	if spec.Minimum != nil && compare(*spec.Minimum) < 0 {
		errs = append(errs, field.Invalid(path, v, fmt.Sprintf("must be greater than or equal to %d", *spec.Minimum)).WithOrigin(OriginMinimum))
	}
	if spec.Maximum != nil && compare(*spec.Maximum) > 0 {
		errs = append(errs, field.Invalid(path, v, fmt.Sprintf("must be less than or equal to %d", *spec.Maximum)).WithOrigin(OriginMaximum))
	}
	return errs
}

func asInteger(v any) (int64, bool) {
	switch n := v.(type) {
	case int64:
		return n, true
	case float64:
		// 2^63 is exactly representable, and is the first float64 outside int64.
		if n != math.Trunc(n) || n < math.MinInt64 || n >= math.MaxInt64 {
			return 0, false
		}
		return int64(n), true
	}
	return 0, false
}

func asNumber(v any) (float64, bool) {
	switch n := v.(type) {
	case int64:
		return float64(n), true
	case float64:
		return n, !math.IsInf(n, 0) && !math.IsNaN(n)
	}
	return 0, false
}

// DecodeJSON decodes raw JSON with numbers as int64 when integral and float64 otherwise.
func DecodeJSON(raw []byte) (any, error) { return decodeJSON(raw) }

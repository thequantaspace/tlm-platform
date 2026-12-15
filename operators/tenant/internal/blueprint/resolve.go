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
	"maps"
	"slices"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// Resolution is the catalog as it applies to one Tenant.
type Resolution struct {
	// Applicable is sorted, and includes blueprints whose tenantSelector is invalid.
	Applicable []string
	// Excluded holds every catalog blueprint that doesn't apply, with the reason.
	Excluded        map[string]Exclusion
	InvalidSelector map[string]error
	// Unmet lists each dependsOn edge of an applicable blueprint whose dependency doesn't apply,
	// sorted by Dependency, then Dependent.
	Unmet []UnmetDependency
}

// UnmetDependency is an applicable Dependent whose Dependency doesn't apply, for Cause.
type UnmetDependency struct {
	Dependent, Dependency string
	Cause                 Exclusion
}

// Resolve explains every blueprint in catalog for t and lists the unmet dependencies.
func Resolve(catalog map[string]*tlmv1alpha1.ServiceBlueprint, t *tlmv1alpha1.Tenant) Resolution {
	res := Resolution{Excluded: map[string]Exclusion{}, InvalidSelector: map[string]error{}}
	for _, name := range slices.Sorted(maps.Keys(catalog)) {
		e, err := Explain(catalog[name], t)
		if err != nil {
			res.InvalidSelector[name] = err
		}
		if e == Included {
			res.Applicable = append(res.Applicable, name)
		} else {
			res.Excluded[name] = e
		}
	}
	for _, name := range res.Applicable {
		for _, dep := range slices.Compact(slices.Sorted(slices.Values(catalog[name].Spec.DependsOn))) {
			cause, excluded := res.Excluded[dep]
			if _, ok := catalog[dep]; !ok {
				cause, excluded = NotRegistered, true
			}
			if excluded {
				res.Unmet = append(res.Unmet, UnmetDependency{Dependent: name, Dependency: dep, Cause: cause})
			}
		}
	}
	slices.SortFunc(res.Unmet, func(a, b UnmetDependency) int {
		return cmp.Or(cmp.Compare(a.Dependency, b.Dependency), cmp.Compare(a.Dependent, b.Dependent))
	})
	return res
}

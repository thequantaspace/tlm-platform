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
	"testing"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/blueprint"
)

// For every combination of plan, enablement and selector, the webhook denies an enabled feature for
// plan or labels exactly when blueprint.Explain, which the reconciler runs, says it doesn't apply.
func TestFeatureRulesAgreeWithExplain(t *testing.T) {
	planSets := [][]tlmv1alpha1.Plan{{free}, {sub}, {free, sub}}
	defaults := []tlmv1alpha1.DefaultEnablement{optIn, optOut}
	selectors := map[string]*metav1.LabelSelector{
		"none":    nil,
		valGold:   {MatchLabels: map[string]string{keyTier: valGold}},
		"notGold": {MatchExpressions: []metav1.LabelSelectorRequirement{{Key: keyTier, Operator: metav1.LabelSelectorOpNotIn, Values: []string{valGold}}}},
		"invalid": {MatchExpressions: []metav1.LabelSelectorRequirement{{Key: keyTier, Operator: "In"}}},
	}
	enabled := map[string]*bool{"unset": nil, "true": new(true), "false": new(false)}
	labelSets := map[string]map[string]string{"none": nil, valGold: {keyTier: valGold}, "silver": {keyTier: "silver"}}

	checked := 0
	for _, plans := range planSets {
		for _, def := range defaults {
			for selName, sel := range selectors {
				for _, plan := range []tlmv1alpha1.Plan{free, sub} {
					for enName, en := range enabled {
						for lblName, lbls := range labelSets {
							name := fmt.Sprintf("plans=%v/%s/selector=%s/plan=%s/enabled=%s/labels=%s", plans, def, selName, plan, enName, lblName)
							bp := newBP(nWidget, def, plans)
							bp.Spec.Eligibility.TenantSelector = sel
							tn := tenant(plan, features{nWidget: {Enabled: en}}, lbls)

							exclusion, err := blueprint.Explain(bp, tn)
							on := blueprint.Enabled(nWidget, def, tn.Spec.Features)
							wantDenied := on && err == nil && exclusion != blueprint.Included

							denied := false
							for _, v := range ValidateTenant(tn, catalogOf(bp)) {
								if v.Rule == RuleTenantFeaturePlan || v.Rule == RuleTenantFeatureSelector {
									denied = true
								}
							}
							if denied != wantDenied {
								t.Errorf("%s: webhook denied=%v, Explain=%q (err %v, enabled %v)", name, denied, exclusion, err, on)
							}
							checked++
						}
					}
				}
			}
		}
	}
	t.Logf("checked %d combinations", checked)
}

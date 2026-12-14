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
	"testing"

	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const gold = "gold"

type bpOpt func(*tlmv1alpha1.ServiceBlueprint)

func plans(p ...tlmv1alpha1.Plan) bpOpt {
	return func(b *tlmv1alpha1.ServiceBlueprint) { b.Spec.Eligibility.Plans = p }
}

func selector(s *metav1.LabelSelector) bpOpt {
	return func(b *tlmv1alpha1.ServiceBlueprint) { b.Spec.Eligibility.TenantSelector = s }
}

func dependsOn(deps ...string) bpOpt {
	return func(b *tlmv1alpha1.ServiceBlueprint) { b.Spec.DependsOn = deps }
}

func optIn(b *tlmv1alpha1.ServiceBlueprint) {
	b.Spec.DefaultEnablement = tlmv1alpha1.DefaultEnablementOptIn
}

// blueprint is an optOut blueprint eligible for the free plan unless opts say otherwise.
func blueprint(name string, opts ...bpOpt) *tlmv1alpha1.ServiceBlueprint {
	b := &tlmv1alpha1.ServiceBlueprint{}
	b.Name = name
	b.Spec.DefaultEnablement = tlmv1alpha1.DefaultEnablementOptOut
	b.Spec.Eligibility.Plans = []tlmv1alpha1.Plan{tlmv1alpha1.PlanFree}
	for _, o := range opts {
		o(b)
	}
	return b
}

func freeTenant(lbls map[string]string, features map[string]tlmv1alpha1.FeatureSpec) *tlmv1alpha1.Tenant {
	tn := &tlmv1alpha1.Tenant{}
	tn.Name = alpha
	tn.Labels = lbls
	tn.Spec.Plan = tlmv1alpha1.PlanFree
	tn.Spec.Features = features
	return tn
}

var (
	matchGold  = &metav1.LabelSelector{MatchLabels: map[string]string{tierKey: gold}}
	invalidSel = &metav1.LabelSelector{
		MatchExpressions: []metav1.LabelSelectorRequirement{{Key: tierKey, Operator: "Bogus"}},
	}
	goldLabels = map[string]string{tierKey: gold}
)

func feature(name string, enabled *bool) map[string]tlmv1alpha1.FeatureSpec {
	return map[string]tlmv1alpha1.FeatureSpec{name: {Enabled: enabled}}
}

func TestExplain(t *testing.T) {
	sub := tlmv1alpha1.PlanSubscription
	tests := []struct {
		name    string
		bp      *tlmv1alpha1.ServiceBlueprint
		tenant  *tlmv1alpha1.Tenant
		want    Exclusion
		wantErr bool
	}{
		{"included", blueprint(widget), freeTenant(nil, nil), Included, false},
		{"plan ineligible", blueprint(widget, plans(sub)), freeTenant(nil, nil), PlanIneligible, false},
		{"no plans at all", blueprint(widget, plans()), freeTenant(nil, nil), PlanIneligible, false},
		{"optOut disabled explicitly", blueprint(widget), freeTenant(nil, feature(widget, new(false))), Disabled, false},
		{"optIn disabled explicitly", blueprint(widget, optIn), freeTenant(nil, feature(widget, new(false))), Disabled, false},
		{"optIn unset", blueprint(widget, optIn), freeTenant(nil, nil), NotEnabled, false},
		{"optIn entry without enabled", blueprint(widget, optIn), freeTenant(nil, feature(widget, nil)), NotEnabled, false},
		{"optIn enabled", blueprint(widget, optIn), freeTenant(nil, feature(widget, new(true))), Included, false},
		{"selector matches", blueprint(widget, selector(matchGold)), freeTenant(goldLabels, nil), Included, false},
		{"selector mismatch", blueprint(widget, selector(matchGold)), freeTenant(map[string]string{tierKey: "tin"}, nil),
			SelectorMismatch, false},
		{"selector mismatch without labels", blueprint(widget, selector(matchGold)), freeTenant(nil, nil), SelectorMismatch, false},
		{"invalid selector", blueprint(widget, selector(invalidSel)), freeTenant(nil, nil), Included, true},

		{"plan before enablement", blueprint(widget, plans(sub), optIn), freeTenant(nil, nil), PlanIneligible, false},
		{"plan before disabled", blueprint(widget, plans(sub)), freeTenant(nil, feature(widget, new(false))), PlanIneligible, false},
		{"plan before selector", blueprint(widget, plans(sub), selector(matchGold)), freeTenant(nil, nil), PlanIneligible, false},
		{"plan before invalid selector", blueprint(widget, plans(sub), selector(invalidSel)), freeTenant(nil, nil),
			PlanIneligible, false},
		{"enablement before selector", blueprint(widget, optIn, selector(matchGold)), freeTenant(nil, nil), NotEnabled, false},
		{"disabled before invalid selector", blueprint(widget, selector(invalidSel)), freeTenant(nil, feature(widget, new(false))),
			Disabled, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			got, err := Explain(tt.bp, tt.tenant)
			if tt.wantErr {
				g.Expect(err).To(MatchError(ContainSubstring("invalid tenantSelector")))
			} else {
				g.Expect(err).NotTo(HaveOccurred())
			}
			g.Expect(got).To(Equal(tt.want))

			applies, aerr := Applies(tt.bp, tt.tenant)
			g.Expect(applies).To(Equal(got == Included))
			if err == nil {
				g.Expect(aerr).NotTo(HaveOccurred())
			} else {
				g.Expect(aerr).To(MatchError(err.Error()))
			}
		})
	}
}

func TestResolve(t *testing.T) {
	catalog := func(bps ...*tlmv1alpha1.ServiceBlueprint) map[string]*tlmv1alpha1.ServiceBlueprint {
		m := map[string]*tlmv1alpha1.ServiceBlueprint{}
		for _, b := range bps {
			m[b.Name] = b
		}
		return m
	}
	sub := tlmv1alpha1.PlanSubscription

	tests := []struct {
		name        string
		catalog     map[string]*tlmv1alpha1.ServiceBlueprint
		tenant      *tlmv1alpha1.Tenant
		applicable  []string
		excluded    map[string]Exclusion
		invalidSels []string
		unmet       []UnmetDependency
	}{
		{"empty catalog", nil, freeTenant(nil, nil), nil, map[string]Exclusion{}, nil, nil},
		{"applicable sorted", catalog(blueprint(zeta), blueprint(alpha), blueprint(gamma), blueprint(beta)),
			freeTenant(nil, nil), []string{alpha, beta, gamma, zeta}, map[string]Exclusion{}, nil, nil},
		{"excluded with reasons",
			catalog(blueprint(alpha), blueprint(beta, plans(sub)), blueprint(gamma, optIn), blueprint(delta),
				blueprint(eps, selector(matchGold))),
			freeTenant(nil, feature(delta, new(false))),
			[]string{alpha},
			map[string]Exclusion{beta: PlanIneligible, gamma: NotEnabled, delta: Disabled, eps: SelectorMismatch}, nil, nil},
		{"invalid selector is applicable and reported",
			catalog(blueprint(alpha, selector(invalidSel)), blueprint(beta)),
			freeTenant(nil, nil), []string{alpha, beta}, map[string]Exclusion{}, []string{alpha}, nil},
		{"met dependency", catalog(blueprint(alpha, dependsOn(beta)), blueprint(beta)),
			freeTenant(nil, nil), []string{alpha, beta}, map[string]Exclusion{}, nil, nil},
		{"unmet with each cause",
			catalog(
				blueprint(widget, dependsOn(beta, gamma, delta, eps, ghost)),
				blueprint(beta, plans(sub)),
				blueprint(gamma, optIn),
				blueprint(delta),
				blueprint(eps, selector(matchGold)),
			),
			freeTenant(nil, feature(delta, new(false))),
			[]string{widget},
			map[string]Exclusion{beta: PlanIneligible, gamma: NotEnabled, delta: Disabled, eps: SelectorMismatch},
			nil,
			[]UnmetDependency{
				{Dependent: widget, Dependency: beta, Cause: PlanIneligible},
				{Dependent: widget, Dependency: delta, Cause: Disabled},
				{Dependent: widget, Dependency: eps, Cause: SelectorMismatch},
				{Dependent: widget, Dependency: gamma, Cause: NotEnabled},
				{Dependent: widget, Dependency: ghost, Cause: NotRegistered},
			}},
		{"excluded dependents report nothing",
			catalog(blueprint(alpha, optIn, dependsOn(ghost)), blueprint(beta, plans(sub), dependsOn(gamma)), blueprint(gamma, optIn)),
			freeTenant(nil, nil), nil, map[string]Exclusion{alpha: NotEnabled, beta: PlanIneligible, gamma: NotEnabled}, nil, nil},
		{"duplicate dependsOn yields one unmet",
			catalog(blueprint(alpha, dependsOn(ghost, beta, ghost, beta, ghost)), blueprint(beta, optIn)),
			freeTenant(nil, nil), []string{alpha}, map[string]Exclusion{beta: NotEnabled}, nil,
			[]UnmetDependency{
				{Dependent: alpha, Dependency: beta, Cause: NotEnabled},
				{Dependent: alpha, Dependency: ghost, Cause: NotRegistered},
			}},
		{"unmet sorted by dependency then dependent",
			catalog(
				blueprint(zeta, dependsOn(gamma, beta)),
				blueprint(alpha, dependsOn(gamma, ghost)),
				blueprint(delta, dependsOn(beta, ghost)),
				blueprint(beta, optIn),
				blueprint(gamma, optIn),
			),
			freeTenant(nil, nil),
			[]string{alpha, delta, zeta},
			map[string]Exclusion{beta: NotEnabled, gamma: NotEnabled},
			nil,
			[]UnmetDependency{
				{Dependent: delta, Dependency: beta, Cause: NotEnabled},
				{Dependent: zeta, Dependency: beta, Cause: NotEnabled},
				{Dependent: alpha, Dependency: gamma, Cause: NotEnabled},
				{Dependent: zeta, Dependency: gamma, Cause: NotEnabled},
				{Dependent: alpha, Dependency: ghost, Cause: NotRegistered},
				{Dependent: delta, Dependency: ghost, Cause: NotRegistered},
			}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			res := Resolve(tt.catalog, tt.tenant)
			g.Expect(res.Applicable).To(Equal(tt.applicable))
			g.Expect(res.Excluded).To(Equal(tt.excluded))
			g.Expect(res.InvalidSelector).To(HaveLen(len(tt.invalidSels)))
			for _, name := range tt.invalidSels {
				g.Expect(res.InvalidSelector).To(HaveKeyWithValue(name, MatchError(ContainSubstring("invalid tenantSelector"))))
			}
			g.Expect(res.Unmet).To(Equal(tt.unmet))
		})
	}
}

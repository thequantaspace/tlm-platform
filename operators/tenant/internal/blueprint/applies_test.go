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

const (
	alpha   = "alpha"
	beta    = "beta"
	gamma   = "gamma"
	widget  = "widget"
	tierKey = "tier"
)

func TestApplies(t *testing.T) {
	bp := func(def tlmv1alpha1.DefaultEnablement, sel *metav1.LabelSelector, plans ...tlmv1alpha1.Plan) *tlmv1alpha1.ServiceBlueprint {
		b := &tlmv1alpha1.ServiceBlueprint{}
		b.Name = widget
		b.Spec.DefaultEnablement = def
		b.Spec.Eligibility = tlmv1alpha1.Eligibility{Plans: plans, TenantSelector: sel}
		return b
	}
	tenant := func(plan tlmv1alpha1.Plan, lbls map[string]string, features map[string]tlmv1alpha1.FeatureSpec) *tlmv1alpha1.Tenant {
		tn := &tlmv1alpha1.Tenant{}
		tn.Name = alpha
		tn.Labels = lbls
		tn.Spec.Plan = plan
		tn.Spec.Features = features
		return tn
	}
	free, sub := tlmv1alpha1.PlanFree, tlmv1alpha1.PlanSubscription
	optIn, optOut := tlmv1alpha1.DefaultEnablementOptIn, tlmv1alpha1.DefaultEnablementOptOut
	matchTier := &metav1.LabelSelector{MatchLabels: map[string]string{tierKey: "gold"}}
	badSel := &metav1.LabelSelector{MatchExpressions: []metav1.LabelSelectorRequirement{{Key: tierKey, Operator: "Bogus"}}}
	on := map[string]tlmv1alpha1.FeatureSpec{widget: {Enabled: new(true)}}
	off := map[string]tlmv1alpha1.FeatureSpec{widget: {Enabled: new(false)}}

	tests := []struct {
		name    string
		bp      *tlmv1alpha1.ServiceBlueprint
		tenant  *tlmv1alpha1.Tenant
		want    bool
		wantErr bool
	}{
		{"plan not eligible", bp(optOut, nil, sub), tenant(free, nil, nil), false, false},
		{"optOut default applies", bp(optOut, nil, free, sub), tenant(free, nil, nil), true, false},
		{"optIn default does not apply", bp(optIn, nil, free), tenant(free, nil, nil), false, false},
		{"optIn enabled by tenant", bp(optIn, nil, free), tenant(free, nil, on), true, false},
		{"optOut disabled by tenant", bp(optOut, nil, free), tenant(free, nil, off), false, false},
		{"selector matches", bp(optOut, matchTier, free), tenant(free, map[string]string{tierKey: "gold"}, nil), true, false},
		{"selector does not match", bp(optOut, matchTier, free), tenant(free, map[string]string{tierKey: "tin"}, nil), false, false},
		{"invalid selector applies with error", bp(optOut, badSel, free), tenant(free, nil, nil), true, true},
		{"ineligible plan wins over invalid selector", bp(optOut, badSel, sub), tenant(free, nil, nil), false, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			got, err := Applies(tt.bp, tt.tenant)
			if tt.wantErr {
				g.Expect(err).To(MatchError(ContainSubstring("invalid tenantSelector")))
			} else {
				g.Expect(err).NotTo(HaveOccurred())
			}
			g.Expect(got).To(Equal(tt.want))
		})
	}
}

func TestEnabled(t *testing.T) {
	optIn, optOut := tlmv1alpha1.DefaultEnablementOptIn, tlmv1alpha1.DefaultEnablementOptOut
	tests := []struct {
		name     string
		def      tlmv1alpha1.DefaultEnablement
		features map[string]tlmv1alpha1.FeatureSpec
		want     bool
	}{
		{"optIn unset", optIn, nil, false},
		{"optOut unset", optOut, nil, true},
		{"empty default unset", "", nil, false},
		{"optIn enabled", optIn, map[string]tlmv1alpha1.FeatureSpec{widget: {Enabled: new(true)}}, true},
		{"optOut disabled", optOut, map[string]tlmv1alpha1.FeatureSpec{widget: {Enabled: new(false)}}, false},
		{"entry without enabled uses default", optOut, map[string]tlmv1alpha1.FeatureSpec{widget: {}}, true},
		{"other feature ignored", optIn, map[string]tlmv1alpha1.FeatureSpec{"gadget": {Enabled: new(true)}}, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			NewWithT(t).Expect(Enabled(widget, tt.def, tt.features)).To(Equal(tt.want))
		})
	}
}

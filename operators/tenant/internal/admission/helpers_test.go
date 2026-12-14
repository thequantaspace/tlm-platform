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
	"slices"
	"testing"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	optIn  = tlmv1alpha1.DefaultEnablementOptIn
	optOut = tlmv1alpha1.DefaultEnablementOptOut
	free   = tlmv1alpha1.PlanFree
	sub    = tlmv1alpha1.PlanSubscription
)

type bpOpt func(*tlmv1alpha1.ServiceBlueprint)

func newBP(name string, def tlmv1alpha1.DefaultEnablement, plans []tlmv1alpha1.Plan, opts ...bpOpt) *tlmv1alpha1.ServiceBlueprint {
	bp := &tlmv1alpha1.ServiceBlueprint{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Spec: tlmv1alpha1.ServiceBlueprintSpec{
			Target:            tlmv1alpha1.BlueprintTarget{APIVersion: "apps.example.test/v1", Kind: "Widget"},
			Eligibility:       tlmv1alpha1.Eligibility{Plans: plans},
			DefaultEnablement: def,
			Readiness:         tlmv1alpha1.Readiness{Condition: "Ready"},
		},
	}
	for _, o := range opts {
		o(bp)
	}
	return bp
}

func deps(names ...string) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.DependsOn = names }
}

func selectLabel(key, value string) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) {
		bp.Spec.Eligibility.TenantSelector = &metav1.LabelSelector{MatchLabels: map[string]string{key: value}}
	}
}

func params(p map[string]tlmv1alpha1.ParameterSpec) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.Parameters = p }
}

func mapping(m map[string]string) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.ValueMapping = m }
}

func ingress(paths ...tlmv1alpha1.IngressPath) bpOpt {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.Ingress = paths }
}

func raw(s string) *apiextensionsv1.JSON { return &apiextensionsv1.JSON{Raw: []byte(s)} }

func catalogOf(bps ...*tlmv1alpha1.ServiceBlueprint) map[string]*tlmv1alpha1.ServiceBlueprint {
	out := map[string]*tlmv1alpha1.ServiceBlueprint{}
	for _, bp := range bps {
		out[bp.Name] = bp
	}
	return out
}

func errorTexts(vs Violations) []string {
	out := make([]string, 0, len(vs))
	for _, v := range vs {
		out = append(out, v.Err.Error())
	}
	return out
}

func expectViolations(t *testing.T, got Violations, want []string) {
	t.Helper()
	if texts := errorTexts(got); !slices.Equal(texts, want) {
		t.Errorf("violations:\n got  %q\n want %q", texts, want)
	}
}

const (
	nAlpha          = "alpha"
	nBeta           = "beta"
	nGated          = "gated"
	nWidget         = "widget"
	nMaxConn        = "maxConnections"
	refPlanReplicas = "plan.replicas"
	keyTier         = "tier"
	valGold         = "gold"
)

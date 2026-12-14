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
	"testing"
	"time"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

var epoch = time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)

func claimant(name string, createdSecond int, deleting bool) tlmv1alpha1.Tenant {
	t := tlmv1alpha1.Tenant{ObjectMeta: metav1.ObjectMeta{
		Name:              name,
		CreationTimestamp: metav1.NewTime(epoch.Add(time.Duration(createdSecond) * time.Second)),
	}}
	if deleting {
		t.DeletionTimestamp = new(metav1.NewTime(epoch.Add(time.Hour)))
	}
	t.Spec.Subdomain = "shared"
	return t
}

func TestSubdomainHolder(t *testing.T) {
	tests := []struct {
		name      string
		claimants []tlmv1alpha1.Tenant
		want      string
	}{
		{"no claimant", nil, ""},
		{"a single claimant", []tlmv1alpha1.Tenant{claimant(nBeta, 5, false)}, nBeta},
		{"the older Tenant wins, even with the larger name", []tlmv1alpha1.Tenant{claimant(nAlpha, 2, false), claimant("zulu", 1, false)}, "zulu"},
		{"an equal timestamp goes to the smaller name", []tlmv1alpha1.Tenant{claimant(nBeta, 1, false), claimant(nAlpha, 1, false)}, nAlpha},
		{"three claimants", []tlmv1alpha1.Tenant{claimant("gamma", 3, false), claimant(nAlpha, 1, false), claimant(nBeta, 2, false)}, nAlpha},
		{"the middle one wins once the first is gone", []tlmv1alpha1.Tenant{claimant("gamma", 3, false), claimant(nBeta, 2, false)}, nBeta},
		{"a Tenant being deleted keeps the host", []tlmv1alpha1.Tenant{claimant(nBeta, 2, false), claimant(nAlpha, 1, true)}, nAlpha},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got := SubdomainHolder(tt.claimants); got != tt.want {
				t.Errorf("SubdomainHolder = %q, want %q", got, tt.want)
			}
		})
	}
}

func TestSubdomainUnique(t *testing.T) {
	self := claimant(nBeta, 9, false)
	const taken = `spec.subdomain: Invalid value: "shared": already used by Tenant alpha`
	tests := []struct {
		name      string
		claimants []tlmv1alpha1.Tenant
		want      []string
	}{
		{"a free subdomain", nil, nil},
		{"only itself", []tlmv1alpha1.Tenant{self}, nil},
		{"taken", []tlmv1alpha1.Tenant{claimant(nAlpha, 1, false), self},
			[]string{taken}},
		{"taken by a Tenant being deleted", []tlmv1alpha1.Tenant{claimant(nAlpha, 1, true)},
			[]string{taken}},
		{"already in conflict names the holder", []tlmv1alpha1.Tenant{claimant("gamma", 3, false), claimant(nAlpha, 1, false)},
			[]string{taken}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got := SubdomainUnique(&self, tt.claimants)
			expectViolations(t, got, tt.want)
			if len(got) > 0 && got[0].Rule != RuleTenantSubdomainUnique {
				t.Errorf("rule = %s", got[0].Rule)
			}
		})
	}
}

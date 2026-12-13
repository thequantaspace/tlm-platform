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

package controller

import (
	"testing"

	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/runtime/schema"
)

func TestKeepChild(t *testing.T) {
	v1 := schema.GroupVersionKind{Group: "example.test", Version: "v1", Kind: "Widget"}
	v2 := v1.GroupKind().WithVersion("v2")
	other := schema.GroupVersionKind{Group: "example.test", Version: "v1", Kind: "Gizmo"}
	applicable := map[string]bool{bpAlpha: true, "beta": true}
	targets := map[string]schema.GroupVersionKind{bpAlpha: v2}

	tests := []struct {
		name         string
		bp           string
		gvk          schema.GroupVersionKind
		keep, record bool
	}{
		{"current target", bpAlpha, v2, true, true},
		{"older version of the target kind", bpAlpha, v1, true, false},
		{"another kind", bpAlpha, other, false, false},
		{"applicable but unresolved", "beta", v1, true, true},
		{"no longer applies", "gone", v1, false, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			keep, record := keepChild(tt.bp, tt.gvk, applicable, targets)
			g.Expect(keep).To(Equal(tt.keep))
			g.Expect(record).To(Equal(tt.record))
		})
	}
}

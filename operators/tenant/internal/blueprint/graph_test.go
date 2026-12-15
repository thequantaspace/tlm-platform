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
)

func TestOrder(t *testing.T) {
	tests := []struct {
		name       string
		edges      map[string][]string
		wantOrder  []string
		wantCycles [][]string
	}{
		{"no edges at all", nil, nil, nil},
		{"no edges sorted by name", map[string][]string{gamma: nil, alpha: nil, beta: {}}, []string{alpha, beta, gamma}, nil},
		{"dependencies first", map[string][]string{alpha: {beta}, beta: {gamma}, gamma: nil}, []string{gamma, beta, alpha}, nil},
		{"ties by name after a dependency resolves",
			map[string][]string{zeta: nil, delta: {zeta}, beta: {zeta}, alpha: {delta}},
			[]string{zeta, beta, delta, alpha}, nil},
		{"diamond", map[string][]string{alpha: nil, beta: {alpha}, gamma: {alpha}, delta: {beta, gamma}},
			[]string{alpha, beta, gamma, delta}, nil},
		{"unknown deps ignored", map[string][]string{alpha: {ghost}, beta: {alpha, "phantom"}}, []string{alpha, beta}, nil},
		{"duplicate deps", map[string][]string{alpha: nil, beta: {alpha, alpha, alpha}}, []string{alpha, beta}, nil},
		{"cycle of two", map[string][]string{beta: {alpha}, alpha: {beta}, gamma: nil}, []string{gamma}, [][]string{{alpha, beta}}},
		{"cycle of three", map[string][]string{alpha: {beta}, beta: {gamma}, gamma: {alpha}, delta: nil},
			[]string{delta}, [][]string{{alpha, beta, gamma}}},
		{"self edge", map[string][]string{alpha: {alpha}, beta: nil}, []string{beta}, [][]string{{alpha}}},
		{"dependents of a cycle excluded, transitively",
			map[string][]string{alpha: {beta}, beta: {alpha}, gamma: {alpha}, delta: {gamma}, eps: nil, zeta: {eps}},
			[]string{eps, zeta}, [][]string{{alpha, beta}}},
		{"several cycles sorted by first name",
			map[string][]string{"y": {"x"}, "x": {"y"}, "c": {"c"}, "m": {"n"}, "n": {"m"}, "free": nil},
			[]string{"free"}, [][]string{{"c"}, {"m", "n"}, {"x", "y"}}},
		{"cycle members depending on outsiders",
			map[string][]string{alpha: {beta, widget}, beta: {alpha}, widget: nil},
			[]string{widget}, [][]string{{alpha, beta}}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			order, cycles := Order(tt.edges)
			if tt.wantOrder == nil {
				g.Expect(order).To(BeEmpty())
			} else {
				g.Expect(order).To(Equal(tt.wantOrder))
			}
			if tt.wantCycles == nil {
				g.Expect(cycles).To(BeEmpty())
			} else {
				g.Expect(cycles).To(Equal(tt.wantCycles))
			}
		})
	}
}

func TestOrderDoesNotMutateInput(t *testing.T) {
	edges := map[string][]string{alpha: {alpha, ghost, alpha}}
	Order(edges)
	NewWithT(t).Expect(edges).To(Equal(map[string][]string{alpha: {alpha, ghost, alpha}}))
}

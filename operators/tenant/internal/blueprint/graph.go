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
	"slices"
	"strings"
)

// Order returns the names of edges in dependency order (dependencies first, ties by name) and every
// cycle as a sorted name list. edges[name] lists the names it depends on; a dependency that is not a
// key of edges is ignored here. Cycle members, and every name that depends on one, are left out of order.
func Order(edges map[string][]string) (order []string, cycles [][]string) {
	deps := knownDeps(edges)
	cycles = stronglyConnectedCycles(deps)

	blocked := map[string]bool{}
	for _, c := range cycles {
		for _, n := range c {
			blocked[n] = true
		}
	}
	for changed := true; changed; {
		changed = false
		for n, ds := range deps {
			if blocked[n] {
				continue
			}
			for _, d := range ds {
				if blocked[d] {
					blocked[n], changed = true, true
					break
				}
			}
		}
	}

	pending := map[string]int{}
	dependents := map[string][]string{}
	for n, ds := range deps {
		if blocked[n] {
			continue
		}
		pending[n] = len(ds)
		for _, d := range ds {
			dependents[d] = append(dependents[d], n)
		}
	}
	var ready []string
	for n, c := range pending {
		if c == 0 {
			ready = append(ready, n)
		}
	}
	for len(ready) > 0 {
		slices.Sort(ready)
		n := ready[0]
		ready = ready[1:]
		order = append(order, n)
		for _, m := range dependents[n] {
			if pending[m]--; pending[m] == 0 {
				ready = append(ready, m)
			}
		}
	}
	return order, cycles
}

// knownDeps drops dependencies on unknown names and duplicate entries.
func knownDeps(edges map[string][]string) map[string][]string {
	out := make(map[string][]string, len(edges))
	for n, ds := range edges {
		kept := []string{}
		for _, d := range ds {
			if _, ok := edges[d]; ok && !slices.Contains(kept, d) {
				kept = append(kept, d)
			}
		}
		out[n] = kept
	}
	return out
}

// stronglyConnectedCycles runs Tarjan's algorithm and returns the components of more than one
// node, plus single nodes with a self-edge, each sorted, and sorted by first name.
func stronglyConnectedCycles(deps map[string][]string) [][]string {
	names := make([]string, 0, len(deps))
	for n := range deps {
		names = append(names, n)
	}
	slices.Sort(names)

	index := map[string]int{}
	low := map[string]int{}
	onStack := map[string]bool{}
	var stack []string
	var cycles [][]string
	next := 0

	var visit func(n string)
	visit = func(n string) {
		index[n], low[n] = next, next
		next++
		stack = append(stack, n)
		onStack[n] = true
		for _, d := range deps[n] {
			if _, seen := index[d]; !seen {
				visit(d)
				low[n] = min(low[n], low[d])
			} else if onStack[d] {
				low[n] = min(low[n], index[d])
			}
		}
		if low[n] != index[n] {
			return
		}
		var comp []string
		for {
			top := stack[len(stack)-1]
			stack = stack[:len(stack)-1]
			onStack[top] = false
			comp = append(comp, top)
			if top == n {
				break
			}
		}
		if len(comp) > 1 || slices.Contains(deps[n], n) {
			slices.Sort(comp)
			cycles = append(cycles, comp)
		}
	}
	for _, n := range names {
		if _, seen := index[n]; !seen {
			visit(n)
		}
	}
	slices.SortFunc(cycles, func(a, b []string) int { return strings.Compare(a[0], b[0]) })
	return cycles
}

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

package rollup

import (
	"testing"

	. "github.com/onsi/gomega"

	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
)

func TestRolloutInProgress(t *testing.T) {
	moving := ServiceOutcome{Blueprint: "alpha", Result: readiness.Result{Reason: readiness.ReasonWorkloadsNotReady, InProgress: true}}
	stuck := svc("beta", false, readiness.ReasonWorkloadsNotReady)
	waiting := svc("gamma", false, ReasonDependenciesNotReady)
	ready := svc("delta", true, readiness.ReasonServiceReady)

	tests := []struct {
		name string
		in   Inputs
		want bool
	}{
		{"all ready", Inputs{Namespace: nsCond(true), Services: []ServiceOutcome{ready}, Ingress: ingCond(true)}, true},
		{"service rolling out", Inputs{Namespace: nsCond(true), Services: []ServiceOutcome{ready, moving}, Ingress: ingCond(true)}, true},
		{"service waiting for a dependency", Inputs{Namespace: nsCond(true), Services: []ServiceOutcome{waiting}, Ingress: ingCond(true)}, true},
		{"service not ready and not moving", Inputs{Namespace: nsCond(true), Services: []ServiceOutcome{moving, stuck}, Ingress: ingCond(true)}, false},
		{"namespace we changed", Inputs{Namespace: nsCond(false), DesiredChanged: true, Ingress: ingCond(true)}, true},
		{"namespace lost readiness", Inputs{Namespace: nsCond(false), Ingress: ingCond(true)}, false},
		{"ingress not processed yet", Inputs{Namespace: nsCond(true), Ingress: ingCond(false), IngressInProgress: true}, true},
		{"ingress not ready", Inputs{Namespace: nsCond(true), Ingress: ingCond(false)}, false},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			NewWithT(t).Expect(RolloutInProgress(tt.in)).To(Equal(tt.want))
		})
	}
}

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

package ingress

import (
	"testing"

	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
)

const (
	statusTrue  = "True"
	statusFalse = "False"
	noStatus    = "no status"
)

func c(t, status, reason string, observed int64) any {
	return map[string]any{"type": t, "status": status, "reason": reason, "message": "m", "observedGeneration": observed}
}

func entry(refKey, ns, name string, conds ...any) any {
	ref := map[string]any{nameKey: name}
	if ns != "" {
		ref["namespace"] = ns
	}
	return map[string]any{refKey: ref, "conditions": conds}
}

func withStatus(kind, name string, generation int64, list string, entries ...any) *unstructured.Unstructured {
	u := &unstructured.Unstructured{Object: map[string]any{}}
	u.SetKind(kind)
	u.SetNamespace(tenantNS)
	u.SetName(name)
	u.SetGeneration(generation)
	if entries != nil {
		u.Object["status"] = map[string]any{list: entries}
	}
	return u
}

func TestRouteReady(t *testing.T) {
	route := func(entries ...any) *unstructured.Unstructured {
		return withStatus("HTTPRoute", "tenant", 2, "parents", entries...)
	}
	parent := func(conds ...any) any { return entry("parentRef", gw.Namespace, gw.Name, conds...) }
	tests := []struct {
		name       string
		route      *unstructured.Unstructured
		wantReady  bool
		wantReason string
		wantMsg    string
	}{
		{noStatus, route(), false, ReasonRoutePending,
			"HTTPRoute tenant-alpha/tenant has no status from gateway-system/shared for generation 2"},
		{"other gateway's parent only", route(entry("parentRef", gw.Namespace, "other", c(condAccepted, statusTrue, "", 2))),
			false, ReasonRoutePending, "has no status from gateway-system/shared"},
		{"same name in another namespace", route(entry("parentRef", "elsewhere", gw.Name, c(condAccepted, statusTrue, "", 2))),
			false, ReasonRoutePending, "has no status"},
		{"malformed entries skipped", route("junk", parent(c(condAccepted, statusTrue, "", 2), c(condResolvedRefs, statusTrue, "", 2))),
			true, ReasonRouteAccepted, ""},
		{"stale observedGeneration", route(parent(c(condAccepted, statusTrue, "", 1), c(condResolvedRefs, statusTrue, "", 2))),
			false, ReasonRoutePending, "for generation 2"},
		{"Accepted=False", route(parent(c(condAccepted, statusFalse, "NotAllowedByListeners", 2), c(condResolvedRefs, statusTrue, "", 2))),
			false, ReasonRouteNotAccepted, "HTTPRoute tenant-alpha/tenant: Accepted=False NotAllowedByListeners: m"},
		{"missing Accepted", route(parent(c(condResolvedRefs, statusTrue, "", 2))),
			false, ReasonRoutePending, "has no Accepted condition from gateway-system/shared"},
		{"ResolvedRefs=False BackendNotFound", route(parent(c(condAccepted, statusTrue, "", 2), c(condResolvedRefs, statusFalse, "BackendNotFound", 2))),
			false, ReasonRoutePending, "ResolvedRefs=False BackendNotFound: m"},
		{"ResolvedRefs=False other", route(parent(c(condAccepted, statusTrue, "", 2), c(condResolvedRefs, statusFalse, "RefNotPermitted", 2))),
			false, ReasonRouteNotAccepted, "ResolvedRefs=False RefNotPermitted"},
		{"missing ResolvedRefs", route(parent(c(condAccepted, statusTrue, "", 2))),
			false, ReasonRoutePending, "has no ResolvedRefs condition"},
		{"both True", route(parent(c(condAccepted, statusTrue, "", 2), c(condResolvedRefs, statusTrue, "", 2))),
			true, ReasonRouteAccepted, "HTTPRoute tenant-alpha/tenant accepted by gateway-system/shared (listener https)"},
		{"parentRef without namespace", route(entry("parentRef", "", gw.Name, c(condAccepted, statusTrue, "", 0), c(condResolvedRefs, statusTrue, "", 0))),
			true, ReasonRouteAccepted, ""},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			ready, reason, msg := RouteReady(tt.route, gw)
			g.Expect(ready).To(Equal(tt.wantReady))
			g.Expect(reason).To(Equal(tt.wantReason))
			g.Expect(msg).To(ContainSubstring(tt.wantMsg))
		})
	}
}

func TestPolicyReady(t *testing.T) {
	policy := func(entries ...any) *unstructured.Unstructured {
		return withStatus("BackendTLSPolicy", gadget, 1, "ancestors", entries...)
	}
	ancestor := func(conds ...any) any { return entry("ancestorRef", gw.Namespace, gw.Name, conds...) }
	tests := []struct {
		name       string
		policy     *unstructured.Unstructured
		wantReady  bool
		wantReason string
		wantMsg    string
	}{
		{"no ancestors", policy(), false, ReasonBackendTLSPolicyPending, "BackendTLSPolicy tenant-alpha/gadget: no status from gateway-system/shared"},
		{"other gateway only", policy(entry("ancestorRef", gw.Namespace, "other", c(condAccepted, statusTrue, "", 1))),
			false, ReasonBackendTLSPolicyPending, noStatus},
		{"stale", withStatus("BackendTLSPolicy", gadget, 3, "ancestors", ancestor(c(condAccepted, statusTrue, "", 2))),
			false, ReasonBackendTLSPolicyPending, noStatus},
		{"no Accepted", policy(ancestor(c(condResolvedRefs, statusTrue, "", 1))), false, ReasonBackendTLSPolicyPending, noStatus},
		{"Accepted True without ResolvedRefs", policy(ancestor(c(condAccepted, statusTrue, "", 1))),
			true, "", "BackendTLSPolicy tenant-alpha/gadget accepted"},
		{"Accepted True with ResolvedRefs True", policy(ancestor(c(condAccepted, statusTrue, "", 1), c(condResolvedRefs, statusTrue, "", 1))),
			true, "", "accepted"},
		{"ResolvedRefs False", policy(ancestor(c(condAccepted, statusTrue, "", 1), c(condResolvedRefs, statusFalse, "InvalidCACertificateRef", 1))),
			false, ReasonBackendTLSPolicyNotAccepted, "BackendTLSPolicy tenant-alpha/gadget: ResolvedRefs=False InvalidCACertificateRef: m"},
		{"Accepted False", policy(ancestor(c(condAccepted, statusFalse, "Conflicted", 1), c(condResolvedRefs, statusFalse, "Other", 1))),
			false, ReasonBackendTLSPolicyNotAccepted, "Accepted=False Conflicted: m"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			ready, reason, msg := PolicyReady(tt.policy, gw)
			g.Expect(ready).To(Equal(tt.wantReady))
			g.Expect(reason).To(Equal(tt.wantReason))
			g.Expect(msg).To(ContainSubstring(tt.wantMsg))
		})
	}
}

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
	"strings"
	"testing"

	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	alpha      = "alpha"
	beta       = "beta"
	gadget     = "gadget"
	tenantNS   = "tenant-alpha"
	host       = "alpha.example.test"
	alphaRoot  = "alpha-root"
	groupKey   = "group"
	nameKey    = "name"
	kindKey    = "kind"
	sharedPath = "/shared"
)

var (
	exact  = tlmv1alpha1.IngressPathTypeExact
	prefix = tlmv1alpha1.IngressPathTypePathPrefix
	regex  = tlmv1alpha1.IngressPathTypeRegularExpression
	gw     = GatewayRef{Namespace: "gateway-system", Name: "shared", Listener: "https"}
	owner  = metav1.OwnerReference{APIVersion: "tlm.quantaspace.com/v1alpha1", Kind: "Tenant", Name: alpha, UID: "uid-1"}
	labels = map[string]string{"app.kubernetes.io/managed-by": "widget-operator"}
)

func path(p string, t tlmv1alpha1.IngressPathType, port int32) tlmv1alpha1.IngressPath {
	return tlmv1alpha1.IngressPath{Path: p, PathType: t, ServicePort: port}
}

type ruleView struct {
	name, pathType, value, backend string
	port                           int64
}

func rules(g *WithT, u *unstructured.Unstructured) []ruleView {
	raw, found, err := unstructured.NestedSlice(u.Object, "spec", "rules")
	g.Expect(err).NotTo(HaveOccurred())
	g.Expect(found).To(BeTrue())
	out := make([]ruleView, 0, len(raw))
	for _, r := range raw {
		m := r.(map[string]any)
		match := m["matches"].([]any)[0].(map[string]any)["path"].(map[string]any)
		backend := m["backendRefs"].([]any)[0].(map[string]any)
		g.Expect(backend[groupKey]).To(Equal(""))
		g.Expect(backend[kindKey]).To(Equal("Service"))
		out = append(out, ruleView{
			name: m[nameKey].(string), pathType: match["type"].(string), value: match["value"].(string),
			backend: backend[nameKey].(string), port: backend["port"].(int64),
		})
	}
	return out
}

func labelsFor(bp string) map[string]string {
	return map[string]string{"app.kubernetes.io/managed-by": "widget-operator", "example.test/service": bp}
}

// routeRules maps each route's name to its rules.
func routeRules(g *WithT, routes []*unstructured.Unstructured) map[string][]ruleView {
	out := map[string][]ruleView{}
	for _, u := range routes {
		out[u.GetName()] = rules(g, u)
	}
	return out
}

func TestHTTPRoutesOrderAndNames(t *testing.T) {
	g := NewWithT(t)
	svcs := []RoutedService{
		{Blueprint: beta, Paths: []tlmv1alpha1.IngressPath{
			path("/", prefix, 8080), path("/api", exact, 8443), path("/api/v1/items", prefix, 80),
		}},
		{Blueprint: alpha, Paths: []tlmv1alpha1.IngressPath{
			path("/", prefix, 80), path("^/re/.*$", regex, 81), path("/api", prefix, 82),
			path("/zz", prefix, 83), path("/aa", prefix, 84), path("/aa", prefix, 84),
		}},
	}
	routes, conflicts := HTTPRoutes(owner, tenantNS, host, gw, svcs, labelsFor)

	g.Expect(routes).To(HaveLen(2))
	g.Expect(routes[0].GetName()).To(Equal(alpha))
	g.Expect(routes[1].GetName()).To(Equal(beta))
	g.Expect(routeRules(g, routes)).To(Equal(map[string][]ruleView{
		alpha: {
			{"alpha-re", "RegularExpression", "^/re/.*$", alpha, 81},
			{"alpha-api", string(prefix), "/api", alpha, 82},
			{"alpha-aa", string(prefix), "/aa", alpha, 84},
			{"alpha-zz", string(prefix), "/zz", alpha, 83},
			{alphaRoot, string(prefix), "/", alpha, 80},
		},
		beta: {
			{"beta-api", string(exact), "/api", beta, 8443},
			{"beta-api-v1-items", string(prefix), "/api/v1/items", beta, 80},
		},
	}))
	g.Expect(conflicts).To(Equal([]PathConflict{{Path: "/", PathType: prefix, Kept: alpha, Dropped: beta}}))
	g.Expect(svcs[0].Blueprint).To(Equal(beta), "input order is not changed")
}

func TestHTTPRoutesDoNotDependOnOtherBlueprints(t *testing.T) {
	g := NewWithT(t)
	alphaSvc := RoutedService{Blueprint: alpha, Paths: []tlmv1alpha1.IngressPath{path("/b", exact, 1), path("/a", exact, 1)}}
	betaSvc := RoutedService{Blueprint: beta, Paths: []tlmv1alpha1.IngressPath{path("/aa", exact, 2), path("/c", regex, 2)}}
	alone, _ := HTTPRoutes(owner, tenantNS, host, gw, []RoutedService{alphaSvc}, labelsFor)
	both, _ := HTTPRoutes(owner, tenantNS, host, gw, []RoutedService{betaSvc, alphaSvc}, labelsFor)
	g.Expect(both[0]).To(Equal(alone[0]), "adding a blueprint changes no other blueprint's route")
}

func TestHTTPRouteObject(t *testing.T) {
	g := NewWithT(t)
	routes, conflicts := HTTPRoutes(owner, tenantNS, host, gw,
		[]RoutedService{{Blueprint: gadget, Paths: []tlmv1alpha1.IngressPath{path("/g", exact, 8443)}}}, labelsFor)
	g.Expect(conflicts).To(BeEmpty())
	g.Expect(routes).To(HaveLen(1))
	u := routes[0]
	g.Expect(u.GroupVersionKind()).To(Equal(HTTPRouteGVK))
	g.Expect(u.GetAPIVersion()).To(Equal("gateway.networking.k8s.io/v1"))
	g.Expect(u.GetNamespace()).To(Equal(tenantNS))
	g.Expect(u.GetName()).To(Equal(gadget))
	g.Expect(u.GetLabels()).To(Equal(labelsFor(gadget)))
	g.Expect(u.GetOwnerReferences()).To(Equal([]metav1.OwnerReference{owner}))
	spec := u.Object["spec"].(map[string]any)
	g.Expect(spec["parentRefs"]).To(Equal([]any{map[string]any{
		groupKey: "gateway.networking.k8s.io", kindKey: "Gateway",
		"namespace": "gateway-system", nameKey: "shared", "sectionName": "https",
	}}))
	g.Expect(spec["hostnames"]).To(Equal([]any{host}))

	none, _ := HTTPRoutes(owner, tenantNS, host, gw, nil, labelsFor)
	g.Expect(none).To(BeEmpty())
}

func TestHTTPRouteRuleNames(t *testing.T) {
	long70 := "/" + strings.Repeat("x", 70)
	long71 := "/" + strings.Repeat("x", 71)
	dashAt63 := "/" + strings.Repeat("x", 55) + "/yyyy"
	tests := []struct {
		name  string
		bp    string
		paths []tlmv1alpha1.IngressPath
		want  []string
	}{
		{"root", alpha, []tlmv1alpha1.IngressPath{path("/", prefix, 80)}, []string{alphaRoot}},
		{"punctuation and case collapse", alpha, []tlmv1alpha1.IngressPath{path("/Foo__Bar//Baz.v2/", exact, 80)},
			[]string{"alpha-foo-bar-baz-v2"}},
		{"regex with no alphanumerics is root", alpha, []tlmv1alpha1.IngressPath{path("^/.*$", regex, 80)}, []string{alphaRoot}},
		{"same slug gets -2", alpha, []tlmv1alpha1.IngressPath{path("/a/b", exact, 80), path("/a-b", exact, 80)},
			[]string{"alpha-a-b", "alpha-a-b-2"}},
		{"same path two types", alpha, []tlmv1alpha1.IngressPath{path("/x", prefix, 80), path("/x", exact, 80)},
			[]string{"alpha-x", "alpha-x-2"}},
		{"suffix skips a taken natural name", alpha,
			[]tlmv1alpha1.IngressPath{path("/x", prefix, 80), path("/x", exact, 80), path("/x-2", exact, 80)},
			[]string{"alpha-x-2", "alpha-x", "alpha-x-3"}},
		{"truncated to 63", gadget, []tlmv1alpha1.IngressPath{path(long70, prefix, 80)},
			[]string{"gadget-" + strings.Repeat("x", 56)}},
		{"truncated names made unique", gadget, []tlmv1alpha1.IngressPath{path(long70, prefix, 80), path(long71, prefix, 80)},
			[]string{"gadget-" + strings.Repeat("x", 56), "gadget-" + strings.Repeat("x", 54) + "-2"}},
		{"trailing dash trimmed after truncation", gadget, []tlmv1alpha1.IngressPath{path(dashAt63, prefix, 80)},
			[]string{"gadget-" + strings.Repeat("x", 55)}},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			g := NewWithT(t)
			routes, _ := HTTPRoutes(owner, tenantNS, host, gw, []RoutedService{{Blueprint: tt.bp, Paths: tt.paths}}, labelsFor)
			g.Expect(routes).To(HaveLen(1))
			var names []string
			for _, r := range rules(g, routes[0]) {
				g.Expect(len(r.name)).To(BeNumerically("<=", 63))
				names = append(names, r.name)
			}
			g.Expect(names).To(Equal(tt.want))
		})
	}
}

func TestHTTPRoutesConflicts(t *testing.T) {
	g := NewWithT(t)
	svcs := []RoutedService{
		{Blueprint: gadget, Paths: []tlmv1alpha1.IngressPath{path(sharedPath, exact, 1), path("/own", prefix, 1)}},
		{Blueprint: beta, Paths: []tlmv1alpha1.IngressPath{path(sharedPath, exact, 2), path(sharedPath, prefix, 2)}},
		{Blueprint: alpha, Paths: []tlmv1alpha1.IngressPath{path(sharedPath, exact, 3)}},
		{Blueprint: "zeta", Paths: []tlmv1alpha1.IngressPath{path(sharedPath, exact, 4)}},
	}
	routes, conflicts := HTTPRoutes(owner, tenantNS, host, gw, svcs, labelsFor)
	g.Expect(conflicts).To(Equal([]PathConflict{
		{Path: sharedPath, PathType: exact, Kept: alpha, Dropped: beta},
		{Path: sharedPath, PathType: exact, Kept: alpha, Dropped: gadget},
		{Path: sharedPath, PathType: exact, Kept: alpha, Dropped: "zeta"},
	}))
	g.Expect(routeRules(g, routes)).To(Equal(map[string][]ruleView{
		alpha:  {{"alpha-shared", string(exact), sharedPath, alpha, 3}},
		beta:   {{"beta-shared", string(prefix), sharedPath, beta, 2}},
		gadget: {{"gadget-own", string(prefix), "/own", gadget, 1}},
	}), "a blueprint whose every path conflicts gets no route")
	g.Expect(ConflictMessage(conflicts)).To(Equal("path /shared (Exact) is declared by alpha and beta; kept alpha"))
	g.Expect(ConflictMessage(nil)).To(BeEmpty())
}

func TestBackendTLSPolicy(t *testing.T) {
	g := NewWithT(t)
	u := BackendTLSPolicy(owner, tenantNS, gadget, labels)
	g.Expect(u.GroupVersionKind()).To(Equal(BackendTLSPolicyGVK))
	g.Expect(ServiceTLSSecretName(gadget)).To(Equal("gadget-tls"))
	g.Expect(u.GetNamespace()).To(Equal(tenantNS))
	g.Expect(u.GetName()).To(Equal(gadget))
	g.Expect(u.GetLabels()).To(Equal(labels))
	g.Expect(u.GetOwnerReferences()).To(Equal([]metav1.OwnerReference{owner}))
	g.Expect(u.Object["spec"]).To(Equal(map[string]any{
		"targetRefs": []any{map[string]any{groupKey: "", kindKey: "Service", nameKey: gadget}},
		"validation": map[string]any{
			"caCertificateRefs": []any{map[string]any{groupKey: "", kindKey: "Secret", nameKey: "gadget-tls"}},
			"hostname":          "gadget.tenant-alpha.svc.cluster.local",
		},
	}))
}

func TestServiceHostname(t *testing.T) {
	NewWithT(t).Expect(ServiceHostname(alpha, tenantNS)).To(Equal("alpha.tenant-alpha.svc.cluster.local"))
}

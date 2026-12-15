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

// Package ingress builds the tenant's HTTPRoute and BackendTLSPolicies (ADR 0001 decisions 14, 33
// and 35) and reads their status.
package ingress

import (
	"cmp"
	"fmt"
	"slices"
	"strconv"
	"strings"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// Gateway API kinds the tenant operator writes, at the version the platform serves as storage.
var (
	HTTPRouteGVK        = schema.GroupVersionKind{Group: gatewayGroup, Version: "v1", Kind: "HTTPRoute"}
	BackendTLSPolicyGVK = schema.GroupVersionKind{Group: gatewayGroup, Version: "v1", Kind: "BackendTLSPolicy"}
)

const (
	gatewayGroup = "gateway.networking.k8s.io"
	// tlsSecretSuffix names the Secret the extended namespace operator's Certificate writes for each
	// service: <service>-tls, whose ca.crt is the platform root CA (ADR 0001 decision 16).
	tlsSecretSuffix = "-tls"

	maxRuleName = 63

	keyName  = "name"
	keyGroup = "group"
	keyKind  = "kind"
)

// GatewayRef names the shared Gateway and the listener tenant routes attach to.
type GatewayRef struct{ Namespace, Name, Listener string }

// RoutedService is a blueprint whose child CR exists and that declares spec.ingress. Its Service
// is named after the blueprint.
type RoutedService struct {
	Blueprint string
	Paths     []tlmv1alpha1.IngressPath
}

// PathConflict is a path that two blueprints declare; the route keeps the first by name.
type PathConflict struct {
	Path     string
	PathType tlmv1alpha1.IngressPathType
	Kept     string
	Dropped  string
}

// ServiceHostname is the Service's cluster DNS name, which its serving certificate carries.
func ServiceHostname(service, ns string) string {
	return service + "." + ns + ".svc.cluster.local"
}

type rule struct {
	blueprint string
	path      tlmv1alpha1.IngressPath
}

var pathTypeRank = map[tlmv1alpha1.IngressPathType]int{
	tlmv1alpha1.IngressPathTypeExact:             0,
	tlmv1alpha1.IngressPathTypeRegularExpression: 1,
	tlmv1alpha1.IngressPathTypePathPrefix:        2,
}

// HTTPRoutes builds one route on the shared Gateway per routed blueprint, named after it, with
// that blueprint's rules only. The Gateway names upstream clusters by route and rule index, so a
// service's clusters never depend on which other blueprints are routed. Within a route the rules
// run Exact, then RegularExpression, then PathPrefix, each longest value first; across routes the
// Gateway API precedence orders them. A blueprint whose every path conflicts gets no route.
// labels gives each blueprint's route labels.
func HTTPRoutes(owner metav1.OwnerReference, ns, host string, gw GatewayRef, svcs []RoutedService,
	labels func(blueprint string) map[string]string) ([]*unstructured.Unstructured, []PathConflict) {
	rules, conflicts := collectRules(svcs)
	byBlueprint := map[string][]rule{}
	var order []string
	for _, r := range rules {
		if _, ok := byBlueprint[r.blueprint]; !ok {
			order = append(order, r.blueprint)
		}
		byBlueprint[r.blueprint] = append(byBlueprint[r.blueprint], r)
	}
	routes := make([]*unstructured.Unstructured, 0, len(order))
	for _, bp := range order {
		routes = append(routes, httpRoute(owner, ns, bp, host, gw, byBlueprint[bp], labels(bp)))
	}
	return routes, conflicts
}

func httpRoute(owner metav1.OwnerReference, ns, name, host string, gw GatewayRef, rules []rule, labels map[string]string) *unstructured.Unstructured {
	slices.SortFunc(rules, func(a, b rule) int {
		return cmp.Or(
			cmp.Compare(pathTypeRank[a.path.PathType], pathTypeRank[b.path.PathType]),
			cmp.Compare(len(b.path.Path), len(a.path.Path)),
			strings.Compare(a.path.Path, b.path.Path),
		)
	})
	used := map[string]bool{}
	out := make([]any, 0, len(rules))
	for _, r := range rules {
		out = append(out, map[string]any{
			keyName: uniqueRuleName(r.blueprint+"-"+slug(r.path.Path), used),
			"matches": []any{map[string]any{
				"path": map[string]any{"type": string(r.path.PathType), "value": r.path.Path},
			}},
			"backendRefs": []any{map[string]any{
				keyGroup: "", keyKind: "Service", keyName: r.blueprint, "port": int64(r.path.ServicePort),
			}},
		})
	}
	u := object(HTTPRouteGVK, ns, name, owner, labels)
	u.Object["spec"] = map[string]any{
		"parentRefs": []any{map[string]any{
			keyGroup: gatewayGroup, keyKind: "Gateway",
			"namespace": gw.Namespace, keyName: gw.Name, "sectionName": gw.Listener,
		}},
		"hostnames": []any{host},
		"rules":     out,
	}
	return u
}

// collectRules flattens the paths. A (pathType, path) pair declared by two blueprints is kept for
// the first blueprint by name; one blueprint repeating its own path keeps one rule.
func collectRules(svcs []RoutedService) ([]rule, []PathConflict) {
	sorted := slices.Clone(svcs)
	slices.SortFunc(sorted, func(a, b RoutedService) int { return strings.Compare(a.Blueprint, b.Blueprint) })

	type key struct {
		t tlmv1alpha1.IngressPathType
		p string
	}
	owner := map[key]string{}
	var rules []rule
	var conflicts []PathConflict
	for _, s := range sorted {
		for _, p := range s.Paths {
			k := key{p.PathType, p.Path}
			if kept, ok := owner[k]; ok {
				if kept != s.Blueprint {
					conflicts = append(conflicts, PathConflict{Path: p.Path, PathType: p.PathType, Kept: kept, Dropped: s.Blueprint})
				}
				continue
			}
			owner[k] = s.Blueprint
			rules = append(rules, rule{blueprint: s.Blueprint, path: p})
		}
	}
	return rules, conflicts
}

// slug turns a path into lowercase alphanumerics joined by single dashes; "/" gives "root".
func slug(path string) string {
	var b strings.Builder
	dash := false
	for _, r := range strings.ToLower(path) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			if dash && b.Len() > 0 {
				b.WriteByte('-')
			}
			b.WriteRune(r)
			dash = false
			continue
		}
		dash = true
	}
	if b.Len() == 0 {
		return "root"
	}
	return b.String()
}

// uniqueRuleName trims name to a DNS label and appends -2, -3, ... when it is taken.
func uniqueRuleName(name string, used map[string]bool) string {
	candidate := trimLabel(name, maxRuleName)
	for n := 2; used[candidate]; n++ {
		suffix := "-" + strconv.Itoa(n)
		candidate = trimLabel(name, maxRuleName-len(suffix)) + suffix
	}
	used[candidate] = true
	return candidate
}

func trimLabel(s string, n int) string {
	if len(s) > n {
		s = s[:n]
	}
	return strings.TrimRight(s, "-")
}

// ServiceTLSSecretName is the Secret holding service's certificate and the root CA.
func ServiceTLSSecretName(service string) string { return service + tlsSecretSuffix }

// BackendTLSPolicy makes the Gateway verify service's certificate against the ca.crt of the
// service's own certificate Secret, which is the platform root CA, and the Service's DNS name.
func BackendTLSPolicy(owner metav1.OwnerReference, ns, service string, labels map[string]string) *unstructured.Unstructured {
	u := object(BackendTLSPolicyGVK, ns, service, owner, labels)
	u.Object["spec"] = map[string]any{
		"targetRefs": []any{map[string]any{keyGroup: "", keyKind: "Service", keyName: service}},
		"validation": map[string]any{
			"caCertificateRefs": []any{map[string]any{keyGroup: "", keyKind: "Secret", keyName: ServiceTLSSecretName(service)}},
			"hostname":          ServiceHostname(service, ns),
		},
	}
	return u
}

func object(gvk schema.GroupVersionKind, ns, name string, owner metav1.OwnerReference, labels map[string]string) *unstructured.Unstructured {
	u := &unstructured.Unstructured{}
	u.SetGroupVersionKind(gvk)
	u.SetNamespace(ns)
	u.SetName(name)
	u.SetLabels(labels)
	u.SetOwnerReferences([]metav1.OwnerReference{owner})
	return u
}

// ConflictMessage describes the first conflict.
func ConflictMessage(c []PathConflict) string {
	if len(c) == 0 {
		return ""
	}
	return fmt.Sprintf("path %s (%s) is declared by %s and %s; kept %s", c[0].Path, c[0].PathType, c[0].Kept, c[0].Dropped, c[0].Kept)
}

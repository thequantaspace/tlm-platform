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

package webhook

import (
	"sync"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/scheme"
	"k8s.io/client-go/rest"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

type blueprintMutation = func(*tlmv1alpha1.ServiceBlueprint)

func validBlueprint(mutate ...blueprintMutation) *tlmv1alpha1.ServiceBlueprint {
	minimum, maximum := int64(1), int64(1000)
	return newBlueprint(unique("bp"), tlmv1alpha1.DefaultEnablementOptIn, both(), append([]blueprintMutation{func(bp *tlmv1alpha1.ServiceBlueprint) {
		bp.Spec.Parameters = map[string]tlmv1alpha1.ParameterSpec{
			"maxConnections": {Type: tlmv1alpha1.ParameterTypeInteger, Default: jsonValue(100), Minimum: &minimum, Maximum: &maximum},
		}
		bp.Spec.ValueMapping = map[string]string{
			"replicaCount":   "plan.replicas",
			"name":           "tenant.name",
			"maxConnections": "features." + bp.Name + ".parameters.maxConnections",
			"alphaEnabled":   "features.alpha.enabled",
			"auth.secret":    "widget-token",
		}
		bp.Spec.Ingress = []tlmv1alpha1.IngressPath{
			{Path: "/widget", PathType: tlmv1alpha1.IngressPathTypePathPrefix, ServicePort: 8080},
			{Path: `/ws/[a-z]+`, PathType: tlmv1alpha1.IngressPathTypeRegularExpression, ServicePort: 8080},
		}
	}}, mutate...)...)
}

// expectBlueprintDeniedEverywhere checks that bad is denied on create (real and dry-run), on update
// by merge patch and on update by server-side apply.
func expectBlueprintDeniedEverywhere(bad blueprintMutation, texts ...string) {
	GinkgoHelper()
	created := validBlueprint(bad)
	expectDenied(k8sClient.Create(ctx, created.DeepCopy(), client.DryRunAll), blueprintWebhook, texts...)
	expectDenied(k8sClient.Create(ctx, created.DeepCopy()), blueprintWebhook, texts...)

	stored := validBlueprint()
	Expect(k8sClient.Create(ctx, stored)).To(Succeed())
	DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, stored))).To(Succeed()) })
	updated := stored.DeepCopy()
	bad(updated)
	expectDenied(k8sClient.Patch(ctx, updated.DeepCopy(), client.MergeFrom(stored)), blueprintWebhook, texts...)
	expectDenied(k8sClient.Apply(ctx, applyConfig(updated), client.FieldOwner(fieldOwner), client.ForceOwnership), blueprintWebhook, texts...)
}

func setMapping(key, value string) blueprintMutation {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.ValueMapping[key] = value }
}

func setIngress(path string, pathType tlmv1alpha1.IngressPathType) blueprintMutation {
	return func(bp *tlmv1alpha1.ServiceBlueprint) {
		bp.Spec.Ingress = []tlmv1alpha1.IngressPath{{Path: path, PathType: pathType, ServicePort: 8080}}
	}
}

func setParameter(spec tlmv1alpha1.ParameterSpec) blueprintMutation {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.Parameters["maxConnections"] = spec }
}

type warningRecorder struct {
	mu       sync.Mutex
	warnings []string
}

func (w *warningRecorder) HandleWarningHeader(_ int, _ string, text string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	w.warnings = append(w.warnings, text)
}

var _ = Describe("ServiceBlueprint webhook", func() {
	It("accepts a valid blueprint and stores nothing on a dry run", func() {
		bp := validBlueprint()
		Expect(k8sClient.Create(ctx, bp.DeepCopy(), client.DryRunAll)).To(Succeed())
		Expect(k8sClient.Get(ctx, client.ObjectKeyFromObject(bp), &tlmv1alpha1.ServiceBlueprint{})).NotTo(Succeed())
		Expect(k8sClient.Create(ctx, bp)).To(Succeed())
		Expect(k8sClient.Delete(ctx, bp)).To(Succeed())
	})

	It("B-selector denies a selector the reconciler can't parse", func() {
		expectBlueprintDeniedEverywhere(func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.Eligibility.TenantSelector = &metav1.LabelSelector{MatchExpressions: []metav1.LabelSelectorRequirement{{Key: "tier", Operator: "In"}}}
		}, "spec.eligibility.tenantSelector: Invalid value:", "for 'in', 'notin' operators, values set can't be empty")
	})

	It("B-vm-key denies an empty key segment", func() {
		expectBlueprintDeniedEverywhere(setMapping("a..b", "x"),
			`spec.valueMapping[a..b]: Invalid value: "a..b": must be dot-separated names with no empty segment`)
	})

	It("B-vm-collision denies a key written into another", func() {
		expectBlueprintDeniedEverywhere(func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.ValueMapping["autoscaling"] = "plan.autoscaling"
			bp.Spec.ValueMapping["autoscaling.enabled"] = "plan.replicas"
		}, `spec.valueMapping[autoscaling.enabled]: Invalid value: "autoscaling.enabled": collides with key "autoscaling"`)
	})

	DescribeTable("B-vm-ref denies references outside the decision 13 grammar",
		func(ref, detail string) {
			expectBlueprintDeniedEverywhere(setMapping("x", ref), `spec.valueMapping[x]: Invalid value: "`+ref+`": `+detail)
		},
		Entry("tenant.subdomain", "tenant.subdomain", `unknown reference "tenant.subdomain"`),
		Entry("plan.", "plan.", `unknown reference "plan."`),
		Entry("features.<x> alone", "features.widget", `unknown reference "features.widget"`),
		Entry("params instead of parameters", "features.widget.params.count", `unknown reference "features.widget.params.count"`),
		Entry("a feature name outside decision 41", "features.video.calls.enabled", `unknown reference "features.video.calls.enabled"`),
		Entry("an uppercase feature name", "features.Widget.enabled", "Widget is not a ServiceBlueprint name (ADR 0001 decision 41)"),
	)

	It("B-vm-own-param denies a reference to an undeclared own parameter", func() {
		expectBlueprintDeniedEverywhere(func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.ValueMapping["typo"] = "features." + bp.Name + ".parameters.maxConection"
		}, "parameter maxConection is not declared in spec.parameters")
	})

	// Server-side apply can't remove a field another manager owns, so only create and a merge patch
	// can drop the default.
	It("B-param-default-needed denies a referenced parameter without a default", func() {
		const text = "spec.parameters[maxConnections].default: Required value: valueMapping references this parameter, so Tenants that omit it need a default"
		bad := setParameter(tlmv1alpha1.ParameterSpec{Type: tlmv1alpha1.ParameterTypeInteger})
		expectDenied(k8sClient.Create(ctx, validBlueprint(bad), client.DryRunAll), blueprintWebhook, text)

		stored := validBlueprint()
		Expect(k8sClient.Create(ctx, stored)).To(Succeed())
		DeferCleanup(func() { Expect(k8sClient.Delete(ctx, stored)).To(Succeed()) })
		updated := stored.DeepCopy()
		bad(updated)
		expectDenied(k8sClient.Patch(ctx, updated, client.MergeFrom(stored)), blueprintWebhook, text)
	})

	DescribeTable("B-param-default denies a default of the wrong type or out of bounds",
		func(def any, text string) {
			minimum, maximum := int64(1), int64(1000)
			expectBlueprintDeniedEverywhere(setParameter(tlmv1alpha1.ParameterSpec{
				Type: tlmv1alpha1.ParameterTypeInteger, Default: jsonValue(def), Minimum: &minimum, Maximum: &maximum,
			}), text)
		},
		Entry("a string on an integer", "50", `spec.parameters[maxConnections].default: Invalid value: "50": must be an integer`),
		Entry("below the minimum", 0, "spec.parameters[maxConnections].default: Invalid value: 0: must be greater than or equal to 1"),
		Entry("above the maximum", 1001, "spec.parameters[maxConnections].default: Invalid value: 1001: must be less than or equal to 1000"),
	)

	DescribeTable("B-path denies paths the Gateway API refuses",
		func(path, detail string) {
			expectBlueprintDeniedEverywhere(setIngress(path, tlmv1alpha1.IngressPathTypePathPrefix),
				`spec.ingress[`+path+`].path: Invalid value: "`+path+`": `+detail)
		},
		Entry("a double slash", "/a//b", "must not contain //"),
		Entry("a dot-dot segment", "/a/../b", "must not contain a . or .. segment"),
		Entry("an encoded slash", "/a%2Fb", "must not contain an encoded slash (%2f or %2F)"),
		Entry("a fragment", "/a#b", "must not contain #"),
	)

	It("B-path-regex denies a RegularExpression path that doesn't compile", func() {
		expectBlueprintDeniedEverywhere(setIngress("/a(b", tlmv1alpha1.IngressPathTypeRegularExpression),
			`spec.ingress[/a(b].path: Invalid value: "/a(b": not a valid RE2 expression: error parsing regexp: missing closing )`)
	})

	It("accepts a dependsOn name that doesn't exist yet and a cycle pair", func() {
		a := newBlueprint(unique("cyca"), tlmv1alpha1.DefaultEnablementOptIn, both())
		b := newBlueprint(unique("cycb"), tlmv1alpha1.DefaultEnablementOptIn, both(), dependsOn(a.Name))
		a.Spec.DependsOn = []string{b.Name, "not-registered"}
		for _, bp := range []*tlmv1alpha1.ServiceBlueprint{a, b} {
			Expect(k8sClient.Create(ctx, bp)).To(Succeed())
			DeferCleanup(func() { Expect(k8sClient.Delete(ctx, bp)).To(Succeed()) })
		}
	})

	It("warns, without denying, about a plan key and a feature nobody registered", func() {
		rec := &warningRecorder{}
		warnCfg := rest.CopyConfig(testEnv.Config)
		warnCfg.WarningHandler = rec
		c, err := client.New(warnCfg, client.Options{Scheme: scheme.Scheme})
		Expect(err).NotTo(HaveOccurred())
		bp := validBlueprint(setMapping("instances", "plan.noSuchKey"), setMapping("ghost", "features.ghost.enabled"))
		Expect(c.Create(ctx, bp, client.DryRunAll)).To(Succeed())
		Expect(rec.warnings).To(ConsistOf(
			"valueMapping[ghost]: features.ghost names no registered ServiceBlueprint",
			"valueMapping[instances]: plan key noSuchKey is not in the tenant operator's plan table; Tenants get ValueMappingFailed until it is added",
		))
	})

	It("never blocks deleting a blueprint that Tenants use", func() {
		bp := validBlueprint()
		Expect(k8sClient.Create(ctx, bp)).To(Succeed())
		waitCached(bp)
		createTenant(newTenant(free, features{bp.Name: on()}, nil))
		Expect(k8sClient.Patch(ctx, bp.DeepCopy(), client.RawPatch(types.MergePatchType, []byte(`{"spec":{"eligibility":{"plans":["subscription"]}}}`)))).To(Succeed())
		Expect(k8sClient.Delete(ctx, bp)).To(Succeed())
	})
})

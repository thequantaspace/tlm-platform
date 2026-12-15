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
	"encoding/json"
	"fmt"
	"sync/atomic"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	apiextensionsv1 "k8s.io/apiextensions-apiserver/pkg/apis/apiextensions/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/apiutil"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	tenantWebhook    = "vtenant.tlm.quantaspace.com"
	blueprintWebhook = "vserviceblueprint.tlm.quantaspace.com"
	selectedLabel    = "e2e.example.test/selected"
	tierLabel        = "e2e.example.test/tier"
	// Each dependency-cause case gates its dependent on a label of its own, so other cases never see it.
	notEnabledCaseLabel = "e2e.example.test/case-not-enabled"
	planCaseLabel       = "e2e.example.test/case-plan"
	selectorCaseLabel   = "e2e.example.test/case-selector"
	seldepLabel         = "e2e.example.test/seldep"
	fieldOwner          = "webhook-test"
)

var counter atomic.Int64

func unique(prefix string) string { return fmt.Sprintf("%s%d", prefix, counter.Add(1)) }

func both() []tlmv1alpha1.Plan {
	return []tlmv1alpha1.Plan{tlmv1alpha1.PlanFree, tlmv1alpha1.PlanSubscription}
}

func newBlueprint(name string, def tlmv1alpha1.DefaultEnablement, plans []tlmv1alpha1.Plan, mutate ...func(*tlmv1alpha1.ServiceBlueprint)) *tlmv1alpha1.ServiceBlueprint {
	bp := &tlmv1alpha1.ServiceBlueprint{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Spec: tlmv1alpha1.ServiceBlueprintSpec{
			Target:            tlmv1alpha1.BlueprintTarget{APIVersion: "apps.example.test/v1alpha1", Kind: "Widget"},
			Eligibility:       tlmv1alpha1.Eligibility{Plans: plans},
			DefaultEnablement: def,
			Readiness:         tlmv1alpha1.Readiness{Condition: "Ready"},
		},
	}
	for _, m := range mutate {
		m(bp)
	}
	return bp
}

func dependsOn(names ...string) func(*tlmv1alpha1.ServiceBlueprint) {
	return func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.DependsOn = names }
}

func selector(key string) func(*tlmv1alpha1.ServiceBlueprint) {
	return func(bp *tlmv1alpha1.ServiceBlueprint) {
		bp.Spec.Eligibility.TenantSelector = &metav1.LabelSelector{MatchLabels: map[string]string{key: valTrue}}
	}
}

// installCatalog creates the made-up catalog every Tenant test uses, and waits for the cache.
//   - alpha: optOut on both plans; needy depends on it.
//   - beta: optIn, subscription only.
//   - gated: optIn, only for Tenants labelled selected.
//   - widget: optIn, with one parameter of each type.
//   - plain: optIn, no parameters.
//   - basis: optOut; later (subscription only) and labeled (tier label) depend on it.
//   - needsopt, needssub and needssel each apply only with their case label, and depend on optdep
//     (optIn), subdep (subscription only) and seldep (seldep label) for the decision 43 causes.
func installCatalog() {
	minCount, maxCount, zero, one := int64(2), int64(10), int64(0), int64(1)
	for _, bp := range []*tlmv1alpha1.ServiceBlueprint{
		newBlueprint(nAlpha, tlmv1alpha1.DefaultEnablementOptOut, both()),
		newBlueprint(nBeta, tlmv1alpha1.DefaultEnablementOptIn, []tlmv1alpha1.Plan{tlmv1alpha1.PlanSubscription}),
		newBlueprint(nGated, tlmv1alpha1.DefaultEnablementOptIn, both(), selector(selectedLabel)),
		newBlueprint(nWidget, tlmv1alpha1.DefaultEnablementOptIn, both(), func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.Parameters = map[string]tlmv1alpha1.ParameterSpec{
				nCount:  {Type: tlmv1alpha1.ParameterTypeInteger, Default: jsonValue(5), Minimum: &minCount, Maximum: &maxCount},
				"ratio": {Type: tlmv1alpha1.ParameterTypeNumber, Minimum: &zero, Maximum: &one},
				"label": {Type: tlmv1alpha1.ParameterTypeString},
				"flag":  {Type: tlmv1alpha1.ParameterTypeBoolean},
			}
			bp.Spec.ValueMapping = map[string]string{nCount: "features.widget.parameters.count"}
		}),
		newBlueprint("plain", tlmv1alpha1.DefaultEnablementOptIn, both()),
		newBlueprint("needy", tlmv1alpha1.DefaultEnablementOptOut, both(), dependsOn(nAlpha)),
		newBlueprint("basis", tlmv1alpha1.DefaultEnablementOptOut, both()),
		newBlueprint("later", tlmv1alpha1.DefaultEnablementOptOut, []tlmv1alpha1.Plan{tlmv1alpha1.PlanSubscription}, dependsOn("basis")),
		newBlueprint("labeled", tlmv1alpha1.DefaultEnablementOptOut, both(), dependsOn("basis"), selector(tierLabel)),
		newBlueprint("optdep", tlmv1alpha1.DefaultEnablementOptIn, both()),
		newBlueprint("needsopt", tlmv1alpha1.DefaultEnablementOptOut, both(), dependsOn("optdep"), selector(notEnabledCaseLabel)),
		newBlueprint("subdep", tlmv1alpha1.DefaultEnablementOptOut, []tlmv1alpha1.Plan{tlmv1alpha1.PlanSubscription}),
		newBlueprint("needssub", tlmv1alpha1.DefaultEnablementOptOut, both(), dependsOn("subdep"), selector(planCaseLabel)),
		newBlueprint("seldep", tlmv1alpha1.DefaultEnablementOptOut, both(), selector(seldepLabel)),
		newBlueprint("needssel", tlmv1alpha1.DefaultEnablementOptOut, both(), dependsOn("seldep"), selector(selectorCaseLabel)),
	} {
		Expect(k8sClient.Create(ctx, bp)).To(Succeed())
		waitCached(bp)
	}
}

func waitCached(obj client.Object) {
	GinkgoHelper()
	Eventually(func() error {
		return cached.Get(ctx, client.ObjectKeyFromObject(obj), obj.DeepCopyObject().(client.Object))
	}).Should(Succeed())
}

func waitUncached(obj client.Object) {
	GinkgoHelper()
	Eventually(func() bool {
		return apierrors.IsNotFound(cached.Get(ctx, client.ObjectKeyFromObject(obj), obj.DeepCopyObject().(client.Object)))
	}).Should(BeTrue())
}

func jsonValue(v any) *apiextensionsv1.JSON {
	GinkgoHelper()
	raw, err := json.Marshal(v)
	Expect(err).NotTo(HaveOccurred())
	return &apiextensionsv1.JSON{Raw: raw}
}

type features = map[string]tlmv1alpha1.FeatureSpec

func on() tlmv1alpha1.FeatureSpec  { return tlmv1alpha1.FeatureSpec{Enabled: new(true)} }
func off() tlmv1alpha1.FeatureSpec { return tlmv1alpha1.FeatureSpec{Enabled: new(false)} }

func withParams(enabled bool, rawJSON string) tlmv1alpha1.FeatureSpec {
	return tlmv1alpha1.FeatureSpec{Enabled: new(enabled), Parameters: &apiextensionsv1.JSON{Raw: []byte(rawJSON)}}
}

func newTenant(plan tlmv1alpha1.Plan, f features, labels map[string]string) *tlmv1alpha1.Tenant {
	name := unique("wh")
	return &tlmv1alpha1.Tenant{
		ObjectMeta: metav1.ObjectMeta{Name: name, Labels: labels},
		Spec: tlmv1alpha1.TenantSpec{
			DisplayName: "Webhook test", Subdomain: name, Plan: plan, Features: f,
			Admin: tlmv1alpha1.TenantAdmin{FirstName: "Ada", LastName: "Example", Email: "admin@example.com"},
		},
	}
}

// renamed is a copy of t with a fresh name and subdomain.
func renamed(t *tlmv1alpha1.Tenant) *tlmv1alpha1.Tenant {
	c := t.DeepCopy()
	c.Name = unique("wh")
	c.Spec.Subdomain = c.Name
	c.ResourceVersion = ""
	return c
}

func createTenant(t *tlmv1alpha1.Tenant) {
	GinkgoHelper()
	Expect(k8sClient.Create(ctx, t)).To(Succeed())
	DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, t))).To(Succeed()) })
}

func getTenant(name string) *tlmv1alpha1.Tenant {
	GinkgoHelper()
	t := &tlmv1alpha1.Tenant{}
	Expect(k8sClient.Get(ctx, client.ObjectKey{Name: name}, t)).To(Succeed())
	return t
}

// expectDenied asserts that the named webhook denied the request with each text.
func expectDenied(err error, webhook string, texts ...string) {
	GinkgoHelper()
	Expect(err).To(HaveOccurred())
	Expect(apierrors.IsInvalid(err)).To(BeTrue(), "expected an Invalid error, got: %v", err)
	Expect(err.Error()).To(ContainSubstring(`admission webhook "%s" denied the request`, webhook))
	for _, text := range texts {
		Expect(err.Error()).To(ContainSubstring(text))
	}
}

// applyConfig turns obj into a server-side apply request with only the fields a user would send.
func applyConfig(obj client.Object) runtime.ApplyConfiguration {
	GinkgoHelper()
	m, err := runtime.DefaultUnstructuredConverter.ToUnstructured(obj)
	Expect(err).NotTo(HaveOccurred())
	u := &unstructured.Unstructured{Object: m}
	for _, f := range []string{"resourceVersion", "uid", "creationTimestamp", "generation", "managedFields"} {
		unstructured.RemoveNestedField(u.Object, "metadata", f)
	}
	unstructured.RemoveNestedField(u.Object, "status")
	gvk, err := apiutil.GVKForObject(obj, k8sClient.Scheme())
	Expect(err).NotTo(HaveOccurred())
	u.SetGroupVersionKind(gvk)
	return client.ApplyConfigurationFromUnstructured(u)
}

// expectTenantDeniedEverywhere checks that bad, applied to the valid base, is denied on create (real
// and dry-run), on update by merge patch and on update by server-side apply, and that the stored
// Tenant keeps its generation.
func expectTenantDeniedEverywhere(base *tlmv1alpha1.Tenant, bad func(*tlmv1alpha1.Tenant), texts ...string) {
	GinkgoHelper()
	created := renamed(base)
	bad(created)
	expectDenied(k8sClient.Create(ctx, created.DeepCopy(), client.DryRunAll), tenantWebhook, texts...)
	expectDenied(k8sClient.Create(ctx, created.DeepCopy()), tenantWebhook, texts...)
	Expect(apierrors.IsNotFound(k8sClient.Get(ctx, client.ObjectKeyFromObject(created), &tlmv1alpha1.Tenant{}))).To(BeTrue())

	stored := renamed(base)
	createTenant(stored)
	updated := stored.DeepCopy()
	bad(updated)
	expectDenied(k8sClient.Patch(ctx, updated.DeepCopy(), client.MergeFrom(stored)), tenantWebhook, texts...)
	expectDenied(k8sClient.Apply(ctx, applyConfig(updated), client.FieldOwner(fieldOwner), client.ForceOwnership), tenantWebhook, texts...)
	Expect(getTenant(stored.Name).Generation).To(Equal(stored.Generation))
}

// expectTenantAccepted checks that t is accepted on create and stores nothing on a dry run.
func expectTenantAccepted(t *tlmv1alpha1.Tenant) {
	GinkgoHelper()
	c := renamed(t)
	Expect(k8sClient.Create(ctx, c.DeepCopy(), client.DryRunAll)).To(Succeed())
	Expect(apierrors.IsNotFound(k8sClient.Get(ctx, client.ObjectKeyFromObject(c), &tlmv1alpha1.Tenant{}))).To(BeTrue())
	createTenant(c)
}

const (
	nAlpha  = "alpha"
	nBeta   = "beta"
	nGated  = "gated"
	nWidget = "widget"
	nCount  = "count"
	nAcme   = "acme"
	valTrue = "true"
)

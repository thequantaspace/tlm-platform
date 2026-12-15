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
	"strings"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	"github.com/prometheus/client_golang/prometheus/testutil"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	free = tlmv1alpha1.PlanFree
	sub  = tlmv1alpha1.PlanSubscription
)

var (
	selected = map[string]string{selectedLabel: valTrue}
)

func setFeatures(f features) func(*tlmv1alpha1.Tenant) {
	return func(t *tlmv1alpha1.Tenant) { t.Spec.Features = f }
}

var _ = Describe("Tenant webhook", func() {
	Context("T-email", func() {
		const msg = "spec.admin.email: Invalid value: must be a plain address local@domain, where local is a dot-atom and domain is a DNS name"

		It("accepts plain addresses", func() {
			t := newTenant(free, nil, nil)
			t.Spec.Admin.Email = "first.last+ops@mail.example.com"
			expectTenantAccepted(t)
		})

		DescribeTable("denies what the schema lets through but isn't a mailbox, without echoing it",
			func(email string) {
				expectTenantDeniedEverywhere(newTenant(free, nil, nil), func(t *tlmv1alpha1.Tenant) { t.Spec.Admin.Email = email }, msg)
				err := k8sClient.Create(ctx, func() *tlmv1alpha1.Tenant {
					t := newTenant(free, nil, nil)
					t.Spec.Admin.Email = email
					return t
				}(), client.DryRunAll)
				Expect(err.Error()).NotTo(ContainSubstring(email))
			},
			Entry("a double dot in the domain", "admin@example..com"),
			Entry("a leading dot", ".admin@example.com"),
			Entry("a trailing dot", "admin.@example.com"),
			Entry("a quoted local part", `"admin"@example.com`),
			Entry("a domain label starting with a hyphen", "admin@-mail.example.com"),
		)
	})

	Context("T-feature-unknown", func() {
		It("accepts a registered blueprint", func() {
			expectTenantAccepted(newTenant(free, features{nAlpha: on()}, nil))
		})

		DescribeTable("denies a key that names no blueprint",
			func(key string) {
				expectTenantDeniedEverywhere(newTenant(free, nil, nil), setFeatures(features{key: on()}),
					`spec.features[`+key+`]: Invalid value: "`+key+`": no ServiceBlueprint has this name`)
			},
			Entry("chat-bots", "chat-bots"),
			Entry("a platform-style key", "crossTenantCommunication"),
			Entry("a dotted key", "alpha.one"),
			Entry("an uppercase key", "Alpha"),
		)
	})

	Context("T-feature-plan", func() {
		const msg = "ServiceBlueprint beta is not available on plan free (eligible plans: subscription)"

		It("accepts an eligible plan, and enabled false on any plan", func() {
			expectTenantAccepted(newTenant(sub, features{nBeta: on()}, nil))
			expectTenantAccepted(newTenant(free, features{nBeta: off()}, nil))
		})

		It("denies enabled true on an ineligible plan", func() {
			expectTenantDeniedEverywhere(newTenant(free, nil, nil), setFeatures(features{nBeta: on()}),
				"spec.features[beta].enabled: Forbidden: "+msg)
		})

		It("denies a plan change, and removing the plan, that make an enabled feature ineligible", func() {
			stored := newTenant(sub, features{nBeta: on()}, nil)
			createTenant(stored)
			expectDenied(k8sClient.Patch(ctx, stored.DeepCopy(), client.RawPatch(types.MergePatchType, []byte(`{"spec":{"plan":"free"}}`))),
				tenantWebhook, "spec.features[beta].enabled: Forbidden: "+msg)
			expectDenied(k8sClient.Patch(ctx, stored.DeepCopy(), client.RawPatch(types.MergePatchType, []byte(`{"spec":{"plan":null}}`))),
				tenantWebhook, "spec.features[beta].enabled: Forbidden: "+msg)
			got := getTenant(stored.Name)
			Expect(got.Spec.Plan).To(Equal(sub))
			Expect(got.Generation).To(Equal(stored.Generation))
		})
	})

	Context("T-feature-selector", func() {
		const msg = "ServiceBlueprint gated applies only to Tenants whose labels match " + selectedLabel + "=true"

		It("accepts a matching label, and enabled false without it", func() {
			expectTenantAccepted(newTenant(free, features{nGated: on()}, selected))
			expectTenantAccepted(newTenant(free, features{nGated: off()}, nil))
		})

		It("denies enabled true without the label", func() {
			expectTenantDeniedEverywhere(newTenant(free, nil, nil), setFeatures(features{nGated: on()}),
				"spec.features[gated].enabled: Forbidden: "+msg)
		})

		It("denies removing the label while the feature is enabled, and accepts an unrelated annotation", func() {
			stored := newTenant(free, features{nGated: on()}, selected)
			createTenant(stored)
			expectDenied(k8sClient.Patch(ctx, stored.DeepCopy(), client.RawPatch(types.MergePatchType,
				[]byte(`{"metadata":{"labels":{"`+selectedLabel+`":null}}}`))), tenantWebhook, msg)
			Expect(getTenant(stored.Name).Labels).To(HaveKeyWithValue(selectedLabel, valTrue))
			Expect(k8sClient.Patch(ctx, stored.DeepCopy(), client.RawPatch(types.MergePatchType,
				[]byte(`{"metadata":{"annotations":{"example.test/note":"x"}}}`)))).To(Succeed())
		})
	})

	Context("T-param", func() {
		It("accepts valid parameters, omitted parameters, and 50.0-style whole numbers", func() {
			expectTenantAccepted(newTenant(free, features{nWidget: withParams(true, `{"count":10,"ratio":0.5,"label":"x","flag":true}`)}, nil))
			expectTenantAccepted(newTenant(free, features{nWidget: on()}, nil))
			expectTenantAccepted(newTenant(free, features{nWidget: withParams(true, `{"count":2.0}`)}, nil))
		})

		DescribeTable("denies invalid parameters, even on a disabled feature",
			func(params, text string) {
				expectTenantDeniedEverywhere(newTenant(free, nil, nil), setFeatures(features{nWidget: withParams(false, params)}), text)
			},
			Entry("T-param-min", `{"count":1}`, "spec.features[widget].parameters.count: Invalid value: 1: must be greater than or equal to 2"),
			Entry("T-param-max", `{"count":11}`, "spec.features[widget].parameters.count: Invalid value: 11: must be less than or equal to 10"),
			Entry("T-param-type integer", `{"count":2.5}`, "spec.features[widget].parameters.count: Invalid value: 2.5: must be an integer"),
			Entry("T-param-type string for an integer", `{"count":"5"}`, `spec.features[widget].parameters.count: Invalid value: "5": must be an integer`),
			Entry("T-param-type number", `{"ratio":1.5}`, "spec.features[widget].parameters.ratio: Invalid value: 1.5: must be less than or equal to 1"),
			Entry("T-param-type string", `{"label":5}`, "spec.features[widget].parameters.label: Invalid value: 5: must be a string"),
			Entry("T-param-type boolean", `{"flag":"true"}`, `spec.features[widget].parameters.flag: Invalid value: "true": must be a boolean`),
			Entry("T-param-unknown", `{"cuont":3}`,
				`spec.features[widget].parameters.cuont: Unsupported value: "cuont": supported values: "count", "flag", "label", "ratio"`),
		)

		// A merge patch with null removes the key, so only create and server-side apply can send a null.
		It("denies a null parameter (T-param-null)", func() {
			const text = "spec.features[widget].parameters.label: Invalid value: null: must not be null"
			bad := setFeatures(features{nWidget: withParams(false, `{"label":null}`)})
			created := newTenant(free, nil, nil)
			bad(created)
			expectDenied(k8sClient.Create(ctx, created.DeepCopy(), client.DryRunAll), tenantWebhook, text)

			stored := newTenant(free, nil, nil)
			createTenant(stored)
			updated := stored.DeepCopy()
			bad(updated)
			expectDenied(k8sClient.Apply(ctx, applyConfig(updated), client.FieldOwner(fieldOwner), client.ForceOwnership), tenantWebhook, text)
		})

		It("denies parameters on a blueprint that declares none (T-param-none)", func() {
			expectTenantDeniedEverywhere(newTenant(free, nil, nil), setFeatures(features{"plain": withParams(true, `{"x":1}`)}),
				"spec.features[plain].parameters: Forbidden: ServiceBlueprint plain declares no parameters")
		})
	})

	Context("T-dependency", func() {
		It("accepts disabling a dependency together with every dependent", func() {
			expectTenantAccepted(newTenant(free, features{nAlpha: off(), "needy": off()}, nil))
		})

		It("denies disabling a dependency an applicable blueprint needs", func() {
			expectTenantDeniedEverywhere(newTenant(free, nil, nil), setFeatures(features{nAlpha: off()}),
				"spec.features[alpha].enabled: Forbidden: alpha is required by needy, which applies to this Tenant (ADR 0001 decision 4)")
		})

		It("denies a plan change, and a label, that make a dependent apply", func() {
			stored := newTenant(free, features{"basis": off()}, nil)
			createTenant(stored)
			expectDenied(k8sClient.Patch(ctx, stored.DeepCopy(), client.RawPatch(types.MergePatchType, []byte(`{"spec":{"plan":"subscription"}}`))),
				tenantWebhook, "spec.features[basis].enabled: Forbidden: basis is required by later, which applies to this Tenant (ADR 0001 decision 4)")
			expectDenied(k8sClient.Patch(ctx, stored.DeepCopy(), client.RawPatch(types.MergePatchType,
				[]byte(`{"metadata":{"labels":{"`+tierLabel+`":"true"}}}`))),
				tenantWebhook, "spec.features[basis].enabled: Forbidden: basis is required by labeled, which applies to this Tenant (ADR 0001 decision 4)")
			got := getTenant(stored.Name)
			Expect(got.Spec.Plan).To(Equal(free))
			Expect(got.Labels).NotTo(HaveKey(tierLabel))
		})
	})

	// The causes ADR 0001 decision 43 adds to decision 4: each would leave the dependent
	// DependencyNotApplicable for good.
	Context("T-dependency causes beyond Disabled", func() {
		setLabels := func(l map[string]string) func(*tlmv1alpha1.Tenant) {
			return func(t *tlmv1alpha1.Tenant) { t.Labels = l }
		}

		It("NotEnabled: denies an optIn dependency left off, and accepts enabling it or disabling the dependent", func() {
			expectTenantDeniedEverywhere(newTenant(free, nil, nil), setLabels(map[string]string{notEnabledCaseLabel: valTrue}),
				"spec.features[optdep].enabled: Required value: optdep is optIn and is required by needsopt, "+
					"which applies to this Tenant; enable optdep or disable needsopt")
			expectTenantAccepted(newTenant(free, features{"optdep": on()}, map[string]string{notEnabledCaseLabel: valTrue}))
			expectTenantAccepted(newTenant(free, features{"needsopt": off()}, map[string]string{notEnabledCaseLabel: valTrue}))
		})

		It("PlanIneligible: denies a plan the dependency isn't on, and accepts the plan it is on", func() {
			expectTenantDeniedEverywhere(newTenant(free, nil, nil), setLabels(map[string]string{planCaseLabel: valTrue}),
				`spec.plan: Invalid value: "free": subdep is not available on plan free and is required by needssub, which applies to this Tenant`)
			expectTenantAccepted(newTenant(sub, nil, map[string]string{planCaseLabel: valTrue}))
		})

		It("SelectorMismatch: denies labels the dependency doesn't match, and accepts them once it does", func() {
			expectTenantDeniedEverywhere(newTenant(free, nil, nil), setLabels(map[string]string{selectorCaseLabel: valTrue}),
				"metadata.labels: Forbidden: seldep applies only to Tenants whose labels match "+seldepLabel+
					"=true and is required by needssel, which applies to this Tenant")
			expectTenantAccepted(newTenant(free, nil, map[string]string{selectorCaseLabel: valTrue, seldepLabel: valTrue}))
		})
	})

	Context("T-subdomain-unique", func() {
		It("denies a second Tenant with a used subdomain on create only", func() {
			holder := newTenant(free, nil, nil)
			createTenant(holder)
			waitCached(holder)

			second := newTenant(free, nil, nil)
			second.Spec.Subdomain = holder.Spec.Subdomain
			text := `spec.subdomain: Invalid value: "` + holder.Spec.Subdomain + `": already used by Tenant ` + holder.Name
			expectDenied(k8sClient.Create(ctx, second.DeepCopy(), client.DryRunAll), tenantWebhook, text)
			expectDenied(k8sClient.Create(ctx, second.DeepCopy()), tenantWebhook, text)
			Expect(k8sClient.Get(ctx, client.ObjectKeyFromObject(second), &tlmv1alpha1.Tenant{})).NotTo(Succeed())

			updated := getTenant(holder.Name)
			Expect(k8sClient.Update(ctx, updated)).To(Succeed())
			updated.Spec.DisplayName = "Renamed"
			Expect(k8sClient.Update(ctx, updated)).To(Succeed())
		})
	})

	It("returns every violation of one request in one response", func() {
		t := newTenant(free, features{"nope": on(), nBeta: on(), nAlpha: off()}, nil)
		t.Spec.Admin.Email = "admin@example..com"
		err := k8sClient.Create(ctx, t, client.DryRunAll)
		expectDenied(err, tenantWebhook,
			`Tenant.tlm.quantaspace.com "`+t.Name+`" is invalid: [spec.admin.email: Invalid value: must be a plain address`,
			`spec.features[nope]: Invalid value: "nope": no ServiceBlueprint has this name`,
			"spec.features[beta].enabled: Forbidden: ServiceBlueprint beta is not available on plan free",
			"spec.features[alpha].enabled: Forbidden: alpha is required by needy")
		Expect(strings.Index(err.Error(), "spec.admin.email")).To(BeNumerically("<", strings.Index(err.Error(), "spec.features[nope]")))
	})

	It("counts admissions and denials by rule, without the Tenant's name", func() {
		denied := testutil.ToFloat64(denialsTotal.WithLabelValues(kindTenant, "T-feature-unknown"))
		allowed := testutil.ToFloat64(admissionTotal.WithLabelValues(kindTenant, "CREATE", valTrue))
		Expect(k8sClient.Create(ctx, newTenant(free, features{"nope": on()}, nil), client.DryRunAll)).NotTo(Succeed())
		Expect(k8sClient.Create(ctx, newTenant(free, nil, nil), client.DryRunAll)).To(Succeed())
		Expect(testutil.ToFloat64(denialsTotal.WithLabelValues(kindTenant, "T-feature-unknown"))).To(Equal(denied + 1))
		Expect(testutil.ToFloat64(admissionTotal.WithLabelValues(kindTenant, "CREATE", valTrue))).To(Equal(allowed + 1))
	})

	Context("after a blueprint the Tenant uses is deleted", func() {
		It("keeps status writes, unrelated updates, fixes and deletes working, and still denies new violations", func() {
			bp := newBlueprint(unique("gone"), tlmv1alpha1.DefaultEnablementOptIn, both())
			Expect(k8sClient.Create(ctx, bp)).To(Succeed())
			waitCached(bp)
			stored := newTenant(free, features{bp.Name: on()}, nil)
			createTenant(stored)

			Expect(k8sClient.Delete(ctx, bp)).To(Succeed())
			waitUncached(bp)

			t := getTenant(stored.Name)
			t.Status.Phase = tlmv1alpha1.TenantPhaseDegraded
			Expect(k8sClient.Status().Update(ctx, t)).To(Succeed())

			Expect(k8sClient.Patch(ctx, getTenant(stored.Name), client.RawPatch(types.MergePatchType,
				[]byte(`{"spec":{"displayName":"Renamed"}}`)))).To(Succeed())
			expectDenied(k8sClient.Patch(ctx, getTenant(stored.Name), client.RawPatch(types.MergePatchType,
				[]byte(`{"spec":{"features":{"nope":{"enabled":true}}}}`))), tenantWebhook, "spec.features[nope]")
			Expect(k8sClient.Patch(ctx, getTenant(stored.Name), client.RawPatch(types.MergePatchType,
				[]byte(`{"spec":{"features":{"`+bp.Name+`":null}}}`)))).To(Succeed())
			Expect(k8sClient.Delete(ctx, getTenant(stored.Name))).To(Succeed())
		})
	})

	It("never calls the webhook for a Tenant that is being deleted (matchConditions)", func() {
		t := newTenant(free, nil, nil)
		t.Finalizers = []string{"example.test/hold"}
		Expect(k8sClient.Create(ctx, t)).To(Succeed())
		Expect(k8sClient.Delete(ctx, t)).To(Succeed())

		updates := testutil.ToFloat64(admissionTotal.WithLabelValues(kindTenant, "UPDATE", "true"))
		patch := []byte(`{"spec":{"features":{"nope":{"enabled":true}}}}`)
		Expect(k8sClient.Patch(ctx, getTenant(t.Name), client.RawPatch(types.MergePatchType, patch))).To(Succeed())
		Expect(k8sClient.Patch(ctx, getTenant(t.Name), client.RawPatch(types.MergePatchType, []byte(`{"metadata":{"finalizers":null}}`)))).To(Succeed())
		Expect(testutil.ToFloat64(admissionTotal.WithLabelValues(kindTenant, "UPDATE", "true"))).To(Equal(updates))
	})

	It("lets a Tenant that is being deleted through, whatever its spec", func() {
		t := newTenant(free, nil, nil)
		t.Finalizers = []string{"example.test/hold"}
		Expect(k8sClient.Create(ctx, t)).To(Succeed())
		Expect(k8sClient.Delete(ctx, t)).To(Succeed())

		patch := []byte(`{"spec":{"features":{"nope":{"enabled":true}}}}`)
		Expect(k8sClient.Patch(ctx, getTenant(t.Name), client.RawPatch(types.MergePatchType, patch))).To(Succeed())
		Expect(k8sClient.Patch(ctx, getTenant(t.Name), client.RawPatch(types.MergePatchType, []byte(`{"metadata":{"finalizers":null}}`)))).To(Succeed())
	})
})

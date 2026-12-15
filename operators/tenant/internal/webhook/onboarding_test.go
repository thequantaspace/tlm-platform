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
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

const (
	adminFrozenMsg = "spec.admin: Forbidden: the admin was provisioned from these values and can't change; " +
		"contact the tenant's admin to change their profile"
	setupPathMsg = `spec.onboarding.provisionAdmin.setupPath: Invalid value: "/start": ` +
		"must be one of this blueprint's Exact ingress paths, because the setup link goes through the tenant route"
)

// adminFirstName is the provisioned admin's first name, which some changes keep.
const adminFirstName = "Ada"

// setupPage is the onboarding blueprint's Exact ingress path and provisionAdmin setupPath.
const setupPage = "/start"

// provisionedAdmin is the admin a frozen Tenant was created with; renamedAdmin is the change a test tries.
var (
	provisionedAdmin = tlmv1alpha1.TenantAdmin{FirstName: adminFirstName, LastName: "Lovelace", Email: "ada@example.com"}
	renamedAdmin     = tlmv1alpha1.TenantAdmin{FirstName: "Grace", LastName: "Hopper", Email: "grace@example.test"}
)

// tenantChange is one way a client sends a changed Tenant to the API server.
type tenantChange func(stored, changed *tlmv1alpha1.Tenant) error

func viaUpdate(_, changed *tlmv1alpha1.Tenant) error {
	return k8sClient.Update(ctx, changed.DeepCopy())
}

func viaMergePatch(stored, changed *tlmv1alpha1.Tenant) error {
	return k8sClient.Patch(ctx, changed.DeepCopy(), client.MergeFrom(stored))
}

func viaApply(_, changed *tlmv1alpha1.Tenant) error {
	return k8sClient.Apply(ctx, applyConfig(changed), client.FieldOwner(fieldOwner), client.ForceOwnership)
}

// storedTenant creates a Tenant with provisionedAdmin and, when provisioned, sets
// status.adminProvisioned through the status subresource. It returns the stored object.
func storedTenant(provisioned bool) *tlmv1alpha1.Tenant {
	GinkgoHelper()
	t := newTenant(free, nil, nil)
	t.Spec.Admin = provisionedAdmin
	createTenant(t)
	if provisioned {
		patch := client.RawPatch(types.MergePatchType, []byte(`{"status":{"adminProvisioned":true}}`))
		Expect(k8sClient.Status().Patch(ctx, t, patch)).To(Succeed())
		Expect(getTenant(t.Name).Status.AdminProvisioned).To(BeTrue())
	}
	return getTenant(t.Name)
}

func withAdmin(t *tlmv1alpha1.Tenant, admin tlmv1alpha1.TenantAdmin) *tlmv1alpha1.Tenant {
	c := t.DeepCopy()
	c.Spec.Admin = admin
	return c
}

// onboardingBlueprint has an Exact ingress path /start, which is its provisionAdmin setup page.
func onboardingBlueprint() *tlmv1alpha1.ServiceBlueprint {
	return newBlueprint(unique("onb"), tlmv1alpha1.DefaultEnablementOptIn, both(), func(bp *tlmv1alpha1.ServiceBlueprint) {
		bp.Spec.Ingress = []tlmv1alpha1.IngressPath{
			{Path: setupPage, PathType: tlmv1alpha1.IngressPathTypeExact, ServicePort: 8443},
			{Path: "/app", PathType: tlmv1alpha1.IngressPathTypePathPrefix, ServicePort: 8443},
		}
		bp.Spec.Onboarding = &tlmv1alpha1.Onboarding{
			ProvisionAdmin: &tlmv1alpha1.ProvisionAdminHook{
				Hook:      tlmv1alpha1.Hook{Path: "/hook/provision", ServicePort: 8443},
				SetupPath: setupPage,
			},
			InviteAdmin: &tlmv1alpha1.Hook{Path: "/hook/invite", ServicePort: 8443},
			AdminStatus: &tlmv1alpha1.Hook{Path: "/hook/status", ServicePort: 8443},
		}
	})
}

func createBlueprint(bp *tlmv1alpha1.ServiceBlueprint) {
	GinkgoHelper()
	Expect(k8sClient.Create(ctx, bp)).To(Succeed())
	DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, bp))).To(Succeed()) })
}

// expectIngressKept asserts that the stored blueprint still has both ingress paths and its generation.
func expectIngressKept(stored *tlmv1alpha1.ServiceBlueprint) {
	GinkgoHelper()
	got := &tlmv1alpha1.ServiceBlueprint{}
	Expect(k8sClient.Get(ctx, client.ObjectKeyFromObject(stored), got)).To(Succeed())
	Expect(got.Spec.Ingress).To(HaveLen(2))
	Expect(got.Generation).To(Equal(stored.Generation))
}

var _ = Describe("Onboarding webhook rules (milestone 8)", func() {
	Context("T-admin-frozen", func() {
		DescribeTable("allows an admin change before the admin is provisioned",
			func(change tenantChange) {
				stored := storedTenant(false)
				Expect(change(stored, withAdmin(stored, renamedAdmin))).To(Succeed())
				Expect(getTenant(stored.Name).Spec.Admin).To(Equal(renamedAdmin))
			},
			Entry("update", tenantChange(viaUpdate)),
			Entry("merge patch", tenantChange(viaMergePatch)),
			Entry("server-side apply", tenantChange(viaApply)),
		)

		DescribeTable("denies an admin change once the admin is provisioned, without echoing any admin value",
			func(change tenantChange, admin tlmv1alpha1.TenantAdmin) {
				stored := storedTenant(true)
				err := change(stored, withAdmin(stored, admin))
				expectDenied(err, tenantWebhook, adminFrozenMsg)
				for _, value := range []string{
					provisionedAdmin.FirstName, provisionedAdmin.LastName, provisionedAdmin.Email,
					admin.FirstName, admin.LastName, admin.Email,
				} {
					Expect(err.Error()).NotTo(ContainSubstring(value))
				}
				got := getTenant(stored.Name)
				Expect(got.Spec.Admin).To(Equal(provisionedAdmin))
				Expect(got.Generation).To(Equal(stored.Generation))
			},
			Entry("update, every field", tenantChange(viaUpdate), renamedAdmin),
			Entry("merge patch, every field", tenantChange(viaMergePatch), renamedAdmin),
			Entry("server-side apply, every field", tenantChange(viaApply), renamedAdmin),
			Entry("merge patch, email only", tenantChange(viaMergePatch),
				tlmv1alpha1.TenantAdmin{FirstName: adminFirstName, LastName: "Lovelace", Email: "lovelace@example.com"}),
			Entry("server-side apply, last name only", tenantChange(viaApply),
				tlmv1alpha1.TenantAdmin{FirstName: adminFirstName, LastName: "Byron", Email: "ada@example.com"}),
		)

		DescribeTable("allows a change to another field once the admin is provisioned",
			func(change tenantChange) {
				stored := storedTenant(true)
				changed := stored.DeepCopy()
				changed.Spec.DisplayName = "Renamed display"
				Expect(change(stored, changed)).To(Succeed())
				got := getTenant(stored.Name)
				Expect(got.Spec.DisplayName).To(Equal("Renamed display"))
				Expect(got.Spec.Admin).To(Equal(provisionedAdmin))
			},
			Entry("update", tenantChange(viaUpdate)),
			Entry("merge patch", tenantChange(viaMergePatch)),
			Entry("server-side apply", tenantChange(viaApply)),
		)
	})

	Context("B-onboarding-setup-path", func() {
		It("accepts a setupPath that is an Exact ingress path", func() {
			bp := onboardingBlueprint()
			Expect(k8sClient.Create(ctx, bp.DeepCopy(), client.DryRunAll)).To(Succeed())
			createBlueprint(bp)
		})

		DescribeTable("denies a setupPath that isn't an Exact ingress path, on create",
			func(mutate blueprintMutation) {
				bp := onboardingBlueprint()
				mutate(bp)
				expectDenied(k8sClient.Create(ctx, bp.DeepCopy(), client.DryRunAll), blueprintWebhook, setupPathMsg)
				expectDenied(k8sClient.Create(ctx, bp.DeepCopy()), blueprintWebhook, setupPathMsg)
			},
			Entry("no ingress at all", func(bp *tlmv1alpha1.ServiceBlueprint) { bp.Spec.Ingress = nil }),
			Entry("only a PathPrefix with that path", func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.Ingress = []tlmv1alpha1.IngressPath{{Path: setupPage, PathType: tlmv1alpha1.IngressPathTypePathPrefix, ServicePort: 8443}}
			}),
			Entry("an Exact path that differs", func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Spec.Ingress = []tlmv1alpha1.IngressPath{{Path: "/started", PathType: tlmv1alpha1.IngressPathTypeExact, ServicePort: 8443}}
			}),
		)

		It("denies an update that removes the Exact path, by merge patch", func() {
			stored := onboardingBlueprint()
			createBlueprint(stored)
			changed := stored.DeepCopy()
			changed.Spec.Ingress = changed.Spec.Ingress[1:]

			expectDenied(k8sClient.Patch(ctx, changed.DeepCopy(), client.MergeFrom(stored)), blueprintWebhook, setupPathMsg)
			expectIngressKept(stored)
		})

		// Server-side apply removes only the list entries the applier owns, so the blueprint is
		// created by the same field owner that later drops the Exact path.
		It("denies an update that removes the Exact path, by server-side apply", func() {
			bp := onboardingBlueprint()
			Expect(k8sClient.Apply(ctx, applyConfig(bp), client.FieldOwner(fieldOwner))).To(Succeed())
			DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, bp))).To(Succeed()) })
			stored := &tlmv1alpha1.ServiceBlueprint{}
			Expect(k8sClient.Get(ctx, client.ObjectKeyFromObject(bp), stored)).To(Succeed())

			changed := bp.DeepCopy()
			changed.Spec.Ingress = changed.Spec.Ingress[1:]
			expectDenied(k8sClient.Apply(ctx, applyConfig(changed), client.FieldOwner(fieldOwner), client.ForceOwnership),
				blueprintWebhook, setupPathMsg)
			expectIngressKept(stored)
		})
	})
})

var _ = Describe("Reserved names in the blueprint webhook (milestone 8, B1)", func() {
	DescribeTable("denies a reserved blueprint name on create, with the CRD rule removed",
		func(name string) {
			bp := validBlueprint(func(bp *tlmv1alpha1.ServiceBlueprint) {
				bp.Name = name
				bp.Spec.ValueMapping["maxConnections"] = "features." + name + ".parameters.maxConnections"
			})
			expectDenied(k8sClient.Create(ctx, bp.DeepCopy(), client.DryRunAll), blueprintWebhook, "metadata.name", "reserved")
			expectDenied(k8sClient.Create(ctx, bp.DeepCopy()), blueprintWebhook, "metadata.name", "reserved")
		},
		Entry("the tenant operator's name", "tlm-tenant-operator"),
		Entry("the built-in ServiceAccount", "default"),
		Entry("the platform collector Service", "otel-collector"),
	)

	It("denies a generated Secret name ending in -tls everywhere, with the CRD rule removed", func() {
		expectBlueprintDeniedEverywhere(func(bp *tlmv1alpha1.ServiceBlueprint) {
			bp.Spec.GeneratedSecrets = []tlmv1alpha1.GeneratedSecret{{Name: bp.Name + "-tls", Key: "KEY"}}
		}, "spec.generatedSecrets[0].name", "-tls")
	})
})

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

package onboarding

import (
	"strings"
	"sync"
	"sync/atomic"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// foreignNote is the data of an invite Secret another owner wrote; we check it is never rewritten.
var foreignNote = map[string][]byte{"note": []byte("written by someone else")}

// putInviteSecret creates the invite Secret in the case's namespace, controlled by the Tenant when
// ours is true, and returns it.
func (c *tc) putInviteSecret(ours bool, data map[string][]byte) *corev1.Secret {
	GinkgoHelper()
	s := &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{Namespace: c.ns, Name: InviteSecretName},
		Type:       corev1.SecretTypeOpaque,
		Data:       data,
	}
	if ours {
		s.Labels = map[string]string{labelManagedBy: managedBy, labelTenant: c.name}
		s.OwnerReferences = []metav1.OwnerReference{ownerRef(c.tenant())}
	}
	Expect(k8sClient.Create(ctx, s)).To(Succeed())
	return s
}

// inviteData is what saveSecret writes for the case's admin and token.
func (c *tc) inviteData(token string) map[string][]byte {
	return map[string][]byte{
		secretKeyToken:     []byte(token),
		secretKeySetupURL:  []byte(SetupLink(c.name+"."+testRootDomain, setupPath, token)),
		secretKeyExpiresAt: []byte(testExpires),
		secretKeyEmail:     []byte(testAdmin.Email),
		secretKeyFirstName: []byte(testAdmin.FirstName),
		secretKeyLastName:  []byte(testAdmin.LastName),
	}
}

// remove stops the case's operator and deletes its Tenant, so the next operator of the same spec
// sees no other case's Tenant.
func (c *tc) remove(op *operator) {
	GinkgoHelper()
	op.stop()
	Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, c.tenant()))).To(Succeed())
	Eventually(func() bool {
		return apierrors.IsNotFound(k8sClient.Get(ctx, types.NamespacedName{Name: c.name}, &tlmv1alpha1.Tenant{}))
	}, timeout, interval).Should(BeTrue())
}

// secretWrites counts the operator's writes to Secrets, by operation.
type secretWrites struct {
	mu  sync.Mutex
	ops map[string]int
}

func (w *secretWrites) record(op string, obj client.Object) {
	if _, ok := obj.(*corev1.Secret); ok {
		w.mu.Lock()
		defer w.mu.Unlock()
		w.ops[op]++
	}
}

func (w *secretWrites) count(op string) int {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.ops[op]
}

var _ = Describe("Tenant onboarding edges (milestone 10)", func() {
	It("reports NoProvisionHook when no applicable blueprint declares provisionAdmin, and calls no hook", func() {
		c := newCase(noOnboarding)
		startOperator(c.app)
		c.setReady()

		cond := c.expectReason(statusFalse, ReasonNoProvisionHook)
		Expect(cond.Message).To(Equal("no applicable ServiceBlueprint declares the provisionAdmin onboarding hook"))
		Expect(cond.ObservedGeneration).To(Equal(c.tenant().Generation))
		Consistently(func() int { return c.app.total() }, 2*time.Second, interval).Should(BeZero())
		st := c.tenant().Status
		Expect([3]bool{st.AdminProvisioned, st.InvitationSent, st.AdminActivated}).To(Equal([3]bool{}))
		Expect(st.Phase).To(Equal(tlmv1alpha1.TenantPhaseReady), "an app without onboarding leaves the Tenant Ready")
		_, held := c.secret()
		Expect(held).To(BeFalse())
		Expect(c.onboardingOwner()).To(ConsistOf(FieldOwner))
	})

	It("reports SecretConflict for a tlm-admin-invite Secret it doesn't control, and calls no hook", func() {
		c := newCase()
		foreign := c.putInviteSecret(false, foreignNote)
		startOperator(c.app)
		c.setReady()

		cond := c.expectReason(statusFalse, ReasonSecretConflict)
		Expect(cond.Message).To(Equal("Secret " + c.ns + "/" + InviteSecretName + " exists and is not controlled by this Tenant"))
		Consistently(func() int { return c.app.total() }, 2*time.Second, interval).Should(BeZero())
		s, held := c.secret()
		Expect(held).To(BeTrue())
		Expect(s.ResourceVersion).To(Equal(foreign.ResourceVersion), "the foreign Secret is left as it is")
		Expect(s.OwnerReferences).To(BeEmpty())
		Expect(c.tenant().Status.AdminProvisioned).To(BeFalse())

		By("proceeding on a retry once the foreign Secret is gone")
		Expect(k8sClient.Delete(ctx, foreign)).To(Succeed())
		c.expectProvisioned(true, false)
		Expect(c.app.adminCount()).To(Equal(1))
		Expect(c.app.sent()).To(Equal(1))
	})

	It("reuses an invite Secret it controls that an interrupted pass left behind, and refuses a foreign one", func() {
		By("rewriting the data of a Secret it controls that holds no token, in place")
		c := newCase(noInviteHook)
		left := c.putInviteSecret(true, map[string][]byte{secretKeyExpiresAt: []byte(testExpires)})
		op := startOperator(c.app)
		c.setReady()
		c.expectReason(statusTrue, ReasonInvitationNotSent)
		s, held := c.secret()
		Expect(held).To(BeTrue())
		Expect(s.UID).To(Equal(left.UID), "the Secret is patched, not replaced")
		Expect(s.Data).To(Equal(c.inviteData(c.app.liveToken(c.key()))))
		Expect(c.app.count(stepProvision)).To(Equal(1))
		c.remove(op)

		By("writing nothing when the Secret it finds already holds the same data")
		c = newCase(noInviteHook)
		writes := &secretWrites{ops: map[string]int{}}
		var stored atomic.Pointer[corev1.Secret]
		var once sync.Once
		op = startOperator(c.app, func(op *operator) {
			op.client.fault = func(o string, obj client.Object) error { writes.record(o, obj); return nil }
			// Another pass stored the token while this one waited on the call.
			op.hooks.afterProvision = func() {
				once.Do(func() {
					defer GinkgoRecover()
					stored.Store(c.putInviteSecret(true, c.inviteData(c.app.liveToken(c.key()))))
				})
			}
		})
		c.setReady()
		c.expectReason(statusTrue, ReasonInvitationNotSent)
		c.expectProvisioned(false, false)
		s, _ = c.secret()
		Expect(s.ResourceVersion).To(Equal(stored.Load().ResourceVersion))
		Expect(writes.count("create")).To(Equal(1), "the create that met AlreadyExists")
		Expect(writes.count("patch")).To(BeZero())
		c.remove(op)

		By("refusing a foreign Secret that appeared during the call, and leaving it as it is")
		c = newCase(noInviteHook)
		var foreign atomic.Pointer[corev1.Secret]
		once = sync.Once{}
		op = startOperator(c.app, func(op *operator) {
			op.hooks.afterProvision = func() {
				once.Do(func() {
					defer GinkgoRecover()
					foreign.Store(c.putInviteSecret(false, foreignNote))
				})
			}
		})
		c.setReady()
		cond := c.expectReason(statusFalse, ReasonSecretConflict)
		Expect(cond.Message).To(Equal("Secret " + c.ns + "/" + InviteSecretName + " exists and is not controlled by this Tenant"))
		Eventually(logs.String, timeout, interval).Should(ContainSubstring(
			"storing the setup link in Secret " + c.ns + "/" + InviteSecretName + ": it exists and is not controlled by this Tenant"))
		s, _ = c.secret()
		Expect(s.ResourceVersion).To(Equal(foreign.Load().ResourceVersion))
		Expect(s.Data).To(Equal(foreignNote))
		Expect(c.tenant().Status.AdminProvisioned).To(BeFalse())
		c.remove(op)

		By("retrying when the Secret was deleted between the AlreadyExists and the read")
		c = newCase(noInviteHook)
		var vanished atomic.Bool
		startOperator(c.app, func(op *operator) {
			op.client.fault = func(o string, obj client.Object) error {
				if _, ok := obj.(*corev1.Secret); ok && o == "create" && vanished.CompareAndSwap(false, true) {
					return apierrors.NewAlreadyExists(schema.GroupResource{Resource: "secrets"}, InviteSecretName)
				}
				return nil
			}
		})
		c.setReady()
		c.expectReason(statusTrue, ReasonInvitationNotSent)
		Expect(logs.String()).To(ContainSubstring(
			"storing the setup link in Secret " + c.ns + "/" + InviteSecretName + ": it was deleted while we wrote it"))
		Expect(c.app.adminCount()).To(Equal(1))
		s, _ = c.secret()
		Expect(s.Data).To(Equal(c.inviteData(c.app.liveToken(c.key()))), "the retry stored the live token")
		prov := c.app.callsOf(stepProvision)
		Expect(prov).To(HaveLen(3), "the first call, its replay, and the reissue")
		Expect(prov[2].reissue).To(BeTrue())
	})

	It("ignores a resend before the first invitation and records it as handled", func() {
		c := newCase()
		c.update(func(t *tlmv1alpha1.Tenant) {
			t.Annotations = map[string]string{tlmv1alpha1.AnnotationResendInvite: "early-1"}
		})
		startOperator(c.app)

		Eventually(func() string { return c.tenant().Status.InviteResendHandled }, timeout, interval).Should(Equal("early-1"))
		Eventually(func() []string { return c.events(EventResendIgnored) }, timeout, interval).Should(ConsistOf(
			"the first invitation hasn't been sent yet; it goes out once the admin is provisioned"))
		c.expectReason(statusFalse, ReasonWaitingForTenantReady)
		Expect(c.app.total()).To(BeZero())
		Expect(c.statusOwners("inviteResendHandled")).To(ConsistOf(FieldOwner))

		By("sending the first invitation once, with no reissue, when the Tenant is ready")
		c.setReady()
		c.expectProvisioned(true, false)
		c.settled()
		Expect(c.app.sent()).To(Equal(1))
		prov := c.app.callsOf(stepProvision)
		Expect(prov).To(HaveLen(1))
		Expect(prov[0].reissue).To(BeFalse())
		Expect(c.tenant().Status.InviteResendHandled).To(Equal("early-1"))
		Expect(c.events(EventResendIgnored)).To(HaveLen(1))
		Expect(strings.Join(c.events(EventResendIgnored), "")).NotTo(ContainSubstring("token="))
	})
})

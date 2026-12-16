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
	"errors"
	"sync"
	"sync/atomic"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	"k8s.io/apimachinery/pkg/api/meta"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

var (
	statusTrue  = metav1.ConditionTrue
	statusFalse = metav1.ConditionFalse
	errDown     = &UnavailableError{Status: 503, Class: "status 503"}
)

var _ = Describe("Tenant onboarding", func() {
	It("makes no call while the Tenant isn't TenantReady", func() {
		c := newCase()
		startOperator(c.app)
		c.expectReason(statusFalse, ReasonWaitingForTenantReady)
		Consistently(func() int { return c.app.total() }, 2*time.Second, interval).Should(BeZero())
		Expect(c.tenant().Status.AdminProvisioned).To(BeFalse())
	})

	It("makes no provision call while the smoke check fails, then proceeds once it passes", func() {
		c := newCase()
		c.app.setSmokeErr(&UnavailableError{Status: 503, Class: "returned 503"})
		startOperator(c.app)
		c.setReady()
		cond := c.expectReason(statusFalse, ReasonSmokeCheckFailed)
		Expect(cond.Message).To(Equal("GET https://" + c.name + "." + testRootDomain + "/start returned 503"))
		Consistently(func() int { return c.app.count(stepProvision) }, 2*time.Second, interval).Should(BeZero())
		Expect(c.tenant().Status.Phase).To(Equal(tlmv1alpha1.TenantPhaseReady), "a failing bootstrap leaves the Tenant Ready")

		c.app.setSmokeErr(nil)
		c.expectProvisioned(true, false)
		Expect(c.app.adminCount()).To(Equal(1))
	})

	It("provisions the admin once, sends one invitation, deletes the token and records each step", func() {
		c := newCase()
		startOperator(c.app)
		c.setReady()
		before := c.tenant()

		cond := c.expectReason(statusTrue, ReasonInvitationSent)
		Expect(cond.Message).To(Equal("blueprint " + c.gadget + " accepted the invitation"))
		c.expectProvisioned(true, false)
		c.expectNoSecret()
		Expect(c.app.adminCount()).To(Equal(1))
		Expect(c.app.sent()).To(Equal(1))

		By("calling provision with the Tenant's idempotency key and no reissue")
		prov := c.app.callsOf(stepProvision)
		Expect(prov).To(HaveLen(1))
		Expect(prov[0].key).To(Equal("tlm-admin-" + string(before.UID)))
		Expect(prov[0].reissue).To(BeFalse())

		By("inviting with the link to the tenant host and the token's key")
		inv := c.app.callsOf(stepInvite)
		Expect(inv).To(HaveLen(1))
		tok := c.app.liveToken(c.key())
		Expect(inv[0].setupURL).To(Equal("https://" + c.name + "." + testRootDomain + "/start?token=" + tok))
		Expect(inv[0].key).To(Equal(InviteKey(before.UID, tok)))

		By("leaving phase, TenantReady and observedGeneration as the main reconciler wrote them")
		after := c.tenant()
		Expect(after.Status.Phase).To(Equal(before.Status.Phase))
		Expect(after.Status.ObservedGeneration).To(Equal(before.Status.ObservedGeneration))
		Expect(meta.FindStatusCondition(after.Status.Conditions, tlmv1alpha1.TenantConditionTenantReady)).
			To(Equal(meta.FindStatusCondition(before.Status.Conditions, tlmv1alpha1.TenantConditionTenantReady)))
		Expect(c.cond().ObservedGeneration).To(Equal(after.Generation))

		By("owning the AdminProvisioned condition and invitationSentAt under its own field manager")
		Expect(c.onboardingOwner()).To(ConsistOf(FieldOwner))
		Expect(after.Status.InvitationSentAt).NotTo(BeNil())
		Expect(after.Status.InvitationSentAt.Time).To(BeTemporally("~", time.Now(), timeout))
		Expect(c.statusOwners("invitationSentAt")).To(ConsistOf(FieldOwner))
		Expect(c.statusOwners("invitationSent")).To(ConsistOf(FieldOwner))

		By("polling until the admin completes setup, then never going back")
		c.app.activate(c.key())
		c.expectReason(statusTrue, ReasonAdminActivated)
		c.expectProvisioned(true, true)
	})

	It("retries a provision call that failed, and records the failure meanwhile", func() {
		c := newCase()
		c.app.failProvision(errDown)
		startOperator(c.app)
		c.setReady()
		cond := c.expectReason(statusFalse, ReasonProvisionFailed)
		Expect(cond.Message).To(Equal("provisionAdmin on blueprint " + c.widget + ": unavailable: status 503"))
		c.expectProvisioned(true, false)
		Expect(c.app.count(stepProvision)).To(Equal(2))
		Expect(c.app.adminCount()).To(Equal(1))
	})

	It("records a rejected provision call with the app's error code", func() {
		c := newCase()
		c.app.failProvision(&RejectedError{Status: 409, Code: "email_taken"})
		startOperator(c.app)
		c.setReady()
		cond := c.expectReason(statusFalse, ReasonProvisionRejected)
		Expect(cond.Message).To(Equal("provisionAdmin on blueprint " + c.widget + ": rejected with 409 email_taken"))
	})

	It("keeps invitationSent false while the invite fails, and sends one email once it recovers", func() {
		c := newCase()
		// Three failures: the first condition write re-queues the Tenant once at once, then backoff applies.
		down := &UnavailableError{Status: 502, Class: "status 502"}
		c.app.failInvite(down, down, down)
		startOperator(c.app)
		c.setReady()
		cond := c.expectReason(statusTrue, ReasonInvitationFailed)
		Expect(cond.Message).To(Equal("inviteAdmin on blueprint " + c.gadget + ": unavailable: status 502"))
		Expect(c.tenant().Status.InvitationSent).To(BeFalse())
		_, held := c.secret()
		Expect(held).To(BeTrue(), "the token waits in the Secret")

		c.expectProvisioned(true, false)
		Expect(c.app.sent()).To(Equal(1))
		inv := c.app.callsOf(stepInvite)
		Expect(inv).To(HaveLen(4))
		for _, retry := range inv[1:] {
			Expect(retry.key).To(Equal(inv[0].key), "every retry carries the same key")
			Expect(retry.setupURL).To(Equal(inv[0].setupURL), "and the same link")
		}
	})

	It("makes no call and writes nothing on later passes once the admin is active", func() {
		c := newCase()
		op := startOperator(c.app)
		c.setReady()
		c.expectProvisioned(true, false)
		c.app.activate(c.key())
		c.expectProvisioned(true, true)
		rv := c.settled()
		status := c.tenant().Status
		calls := c.app.total()

		By("restarting the operator, which passes over every Tenant again")
		op.stop()
		startOperator(c.app)
		Consistently(func() string { return c.tenant().ResourceVersion }, 3*time.Second, interval).Should(Equal(rv))

		By("touching a label and an annotation the controller ignores")
		c.update(func(t *tlmv1alpha1.Tenant) { t.Labels["touch"] = "1"; t.Annotations = map[string]string{"touch": "1"} })
		touched := c.tenant().ResourceVersion
		Consistently(func() string { return c.tenant().ResourceVersion }, 3*time.Second, interval).Should(Equal(touched))
		Expect(c.app.total()).To(Equal(calls))
		Expect(c.tenant().Status).To(Equal(status))
	})

	Describe("restarts", func() {
		It("before the provision call: the fresh operator runs normally", func() {
			c := newCase()
			first := startOperator(c.app)
			c.expectReason(statusFalse, ReasonWaitingForTenantReady)
			first.stop()
			c.setReady()
			startOperator(c.app)
			c.expectProvisioned(true, false)
			Expect(c.app.adminCount()).To(Equal(1))
			Expect(c.app.sent()).To(Equal(1))
		})

		It("after the provision call succeeded and before the token was stored: one admin, a reissued token", func() {
			c := newCase()
			first := startOperator(c.app, func(op *operator) { op.hooks.afterProvision = op.hooks.crash.trip })
			c.setReady()
			Eventually(func() int { return c.app.adminCount() }, timeout, interval).Should(Equal(1))
			first.stop()
			_, stored := c.secret()
			Expect(stored).To(BeFalse())
			firstToken := c.app.liveToken(c.key())

			startOperator(c.app)
			c.expectProvisioned(true, false)
			Expect(c.app.adminCount()).To(Equal(1))
			Expect(c.app.sent()).To(Equal(1))
			prov := c.app.callsOf(stepProvision)
			Expect(prov).To(HaveLen(3), "the first call, its replay, and the reissue")
			Expect(prov[1].reissue).To(BeFalse())
			Expect(prov[2].reissue).To(BeTrue())
			Expect(c.app.liveToken(c.key())).NotTo(Equal(firstToken), "the lost token is invalid")
			Expect(c.app.callsOf(stepInvite)[0].setupURL).To(HaveSuffix("token=" + c.app.liveToken(c.key())))
		})

		It("after the token was stored and before adminProvisioned was written: no second provision call", func() {
			c := newCase()
			first := startOperator(c.app, func(op *operator) {
				op.client.fault = func(op2 string, obj client.Object) error {
					if op2 == opStatus && setsFlag(obj, "adminProvisioned") {
						op.hooks.crash.trip()
					}
					return nil
				}
			})
			c.setReady()
			Eventually(func() bool { _, ok := c.secret(); return ok }, timeout, interval).Should(BeTrue())
			first.stop()
			Expect(c.tenant().Status.AdminProvisioned).To(BeFalse())

			startOperator(c.app)
			c.expectProvisioned(true, false)
			Expect(c.app.count(stepProvision)).To(Equal(1))
			Expect(c.app.sent()).To(Equal(1))
		})

		It("after adminProvisioned and before the invitation: one invitation", func() {
			c := newCase()
			first := startOperator(c.app, func(op *operator) { op.hooks.beforeInvite = op.hooks.crash.trip })
			c.setReady()
			c.expectProvisioned(false, false)
			first.stop()
			Expect(c.app.sent()).To(BeZero())

			startOperator(c.app)
			c.expectProvisioned(true, false)
			Expect(c.app.count(stepProvision)).To(Equal(1))
			Expect(c.app.sent()).To(Equal(1))
		})

		It("after invitationSent and before the token was deleted: the Secret goes, nothing is resent", func() {
			c := newCase()
			first := startOperator(c.app, func(op *operator) {
				op.client.fault = func(op2 string, _ client.Object) error {
					if op2 == "delete" {
						op.hooks.crash.trip()
					}
					return nil
				}
			})
			c.setReady()
			c.expectProvisioned(true, false)
			first.stop()
			_, held := c.secret()
			Expect(held).To(BeTrue())

			startOperator(c.app)
			c.expectNoSecret()
			Expect(c.app.count(stepInvite)).To(Equal(1))
			Expect(c.app.sent()).To(Equal(1))
		})

		It("between a successful invitation and its status write: the retry resends the same link, answered as a duplicate", func() {
			c := newCase()
			var failed atomic.Bool
			startOperator(c.app, func(op *operator) {
				op.client.fault = func(op2 string, obj client.Object) error {
					if op2 == opStatus && setsFlag(obj, "invitationSent") && failed.CompareAndSwap(false, true) {
						return errors.New("injected: the status write after the invitation failed")
					}
					return nil
				}
			})
			c.setReady()
			c.expectProvisioned(true, false)
			Expect(c.app.adminCount()).To(Equal(1))
			inv := c.app.callsOf(stepInvite)
			Expect(inv).To(HaveLen(2))
			Expect(inv[1].key).To(Equal(inv[0].key))
			Expect(inv[1].setupURL).To(Equal(inv[0].setupURL))
			Expect(inv[0].duplicate).To(BeFalse())
			Expect(inv[1].duplicate).To(BeTrue())
			Expect(c.app.sent()).To(Equal(1))
			Expect(c.tenant().Status.InvitationSentAt).NotTo(BeNil(), "written by the same patch as invitationSent")
		})

		It("after a resend: the fresh operator polls at the 30s minimum, timed from invitationSentAt", func() {
			c := newCase()
			first := startOperator(c.app)
			c.setReady()
			c.expectProvisioned(true, false)

			By("dating the first invitation an hour back, so its age alone would poll every 6 minutes")
			hourAgo := metav1.NewTime(time.Now().Add(-time.Hour).Truncate(time.Second))
			Eventually(func() error {
				t := c.tenant()
				meta.FindStatusCondition(t.Status.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned).LastTransitionTime = hourAgo
				t.Status.InvitationSentAt = &hourAgo
				return k8sClient.Status().Update(ctx, t)
			}, timeout, interval).Should(Succeed())

			c.annotate(tlmv1alpha1.AnnotationResendInvite, "r1")
			Eventually(func() string { return c.tenant().Status.InviteResendHandled }, timeout, interval).Should(Equal("r1"))
			c.expectProvisioned(true, false)
			Eventually(c.app.sent, timeout, interval).Should(Equal(2))
			first.stop()
			rv := c.settled()
			resent := c.tenant().Status
			Expect(resent.InvitationSentAt.Time).To(BeTemporally("~", time.Now(), timeout))
			Expect(meta.FindStatusCondition(resent.Conditions, tlmv1alpha1.TenantConditionAdminProvisioned).LastTransitionTime).
				To(Equal(hourAgo), "a resend keeps the condition True, so its lastTransitionTime stays an hour old")
			polls, logged := c.app.count(stepAdminStatus), len(c.pollLogs())

			By("starting a fresh operator with the production poll bounds")
			startOperator(c.app, func(op *operator) { op.pollMin, op.pollMax = DefaultPollMin, DefaultPollMax })
			Eventually(c.pollLogs, timeout, interval).Should(HaveLen(logged + 1))
			Expect(c.pollLogs()[logged:]).To(Equal([]string{DefaultPollMin.String()}))
			Consistently(func() int { return c.app.count(stepAdminStatus) }, 3*time.Second, interval).Should(Equal(polls + 1))

			By("writing nothing on the fresh operator's pass")
			Expect(c.tenant().ResourceVersion).To(Equal(rv))
			Expect(c.tenant().Status).To(Equal(resent))
		})
	})

	It("without an invite hook, keeps the link in the Secret and names it in one event", func() {
		c := newCase(noInviteHook)
		startOperator(c.app)
		c.setReady()
		cond := c.expectReason(statusTrue, ReasonInvitationNotSent)
		Expect(cond.Message).To(ContainSubstring("the setup link is in Secret " + c.ns + "/" + InviteSecretName + ", key setupURL"))
		s, held := c.secret()
		Expect(held).To(BeTrue())
		Expect(string(s.Data["setupURL"])).To(HavePrefix("https://" + c.name + "." + testRootDomain + "/start?token="))
		Expect(s.OwnerReferences).To(HaveLen(1))
		Expect(s.OwnerReferences[0].UID).To(Equal(c.tenant().UID))
		Eventually(func() []string { return c.events(EventInvitationNotSent) }, timeout, interval).Should(HaveLen(1))
		Expect(c.events(EventInvitationNotSent)[0]).To(ContainSubstring(c.ns + "/" + InviteSecretName))
		Expect(c.events(EventInvitationNotSent)[0]).NotTo(ContainSubstring("token="))

		c.settled()
		Expect(c.tenant().Status.InvitationSent).To(BeFalse())
		Expect(c.app.count(stepInvite)).To(BeZero())
		Expect(c.events(EventInvitationNotSent)).To(HaveLen(1), "once, not on every pass")

		By("deleting the Secret once the admin is active")
		c.app.activate(c.key())
		c.expectProvisioned(false, true)
		c.expectNoSecret()
	})

	Describe("resend", func() {
		It("reissues the token and sends once for a new value, and nothing for the same value", func() {
			c := newCase()
			startOperator(c.app)
			c.setReady()
			c.expectProvisioned(true, false)
			oldToken := c.app.liveToken(c.key())

			c.annotate(tlmv1alpha1.AnnotationResendInvite, "r1")
			Eventually(func() string { return c.tenant().Status.InviteResendHandled }, timeout, interval).Should(Equal("r1"))
			c.expectProvisioned(true, false)
			Eventually(c.app.sent, timeout, interval).Should(Equal(2))
			newToken := c.app.liveToken(c.key())
			Expect(newToken).NotTo(Equal(oldToken), "the old token is invalid")
			inv := c.app.callsOf(stepInvite)
			Expect(inv[1].setupURL).To(HaveSuffix("token=" + newToken))
			Expect(inv[1].key).NotTo(Equal(inv[0].key))
			c.expectNoSecret()

			By("re-applying the same value")
			c.update(func(t *tlmv1alpha1.Tenant) {
				t.Labels["touch"] = "2"
				t.Annotations[tlmv1alpha1.AnnotationResendInvite] = "r1"
			})
			Consistently(c.app.sent, 2*time.Second, interval).Should(Equal(2))
			Expect(c.app.count(stepProvision)).To(Equal(2), "the first call and one reissue")
		})

		It("records a resend on an active admin and says so in an event", func() {
			c := newCase()
			startOperator(c.app)
			c.setReady()
			c.expectProvisioned(true, false)
			c.app.activate(c.key())
			c.expectProvisioned(true, true)
			provisions := c.app.count(stepProvision)

			c.annotate(tlmv1alpha1.AnnotationResendInvite, "again")
			Eventually(func() string { return c.tenant().Status.InviteResendHandled }, timeout, interval).Should(Equal("again"))
			Eventually(func() []string { return c.events(EventResendIgnored) }, timeout, interval).Should(HaveLen(1))
			Expect(c.app.count(stepProvision)).To(Equal(provisions))
			Expect(c.app.sent()).To(Equal(1))
			c.expectProvisioned(true, true)
		})
	})

	It("keeps spec.admin frozen without the webhook once the admin is provisioned (CEL)", func() {
		c := newCase()
		startOperator(c.app)
		c.setReady()
		c.expectProvisioned(true, false)
		c.settled()
		provisions, invites := c.app.count(stepProvision), c.app.count(stepInvite)

		for _, mut := range []func(*tlmv1alpha1.TenantAdmin){
			func(a *tlmv1alpha1.TenantAdmin) { a.Email = otherEmail },
			func(a *tlmv1alpha1.TenantAdmin) { a.FirstName = "Other" },
			func(a *tlmv1alpha1.TenantAdmin) { a.LastName = "Other" },
		} {
			t := c.tenant()
			mut(&t.Spec.Admin)
			err := k8sClient.Update(ctx, t)
			Expect(apierrors.IsInvalid(err)).To(BeTrue(), "got %v", err)
			Expect(err.Error()).To(ContainSubstring("spec.admin can't change once status.adminProvisioned is true"))
			Expect(err.Error()).NotTo(ContainSubstring("admission webhook"))
		}
		Consistently(func() [2]int { return [2]int{c.app.count(stepProvision), c.app.count(stepInvite)} }, 2*time.Second, interval).
			Should(Equal([2]int{provisions, invites}))
		Expect(c.tenant().Spec.Admin).To(Equal(testAdmin))
	})

	It("sends the invitation to the provisioned admin when spec.admin changed before adminProvisioned was recorded", func() {
		c := newCase()
		var once sync.Once
		startOperator(c.app, func(op *operator) {
			op.hooks.afterProvision = func() {
				once.Do(func() {
					// Not provisioned yet, so CEL allows it: the change lands between the call and the status write.
					_ = retryOnConflict(func() error {
						t := &tlmv1alpha1.Tenant{}
						if err := k8sClient.Get(ctx, client.ObjectKey{Name: c.name}, t); err != nil {
							return err
						}
						t.Spec.Admin.Email = otherEmail
						return k8sClient.Update(ctx, t)
					})
				})
			}
		})
		c.setReady()
		c.expectProvisioned(true, false)
		Expect(c.tenant().Spec.Admin.Email).To(Equal(otherEmail), "the change landed before adminProvisioned")

		calls := c.app.callsOf(stepInvite)
		Expect(calls).NotTo(BeEmpty())
		for _, call := range calls {
			Expect(call.email).To(Equal(testAdmin.Email))
		}
		Expect(c.app.sent()).To(Equal(1))
		Expect(c.app.adminCount()).To(Equal(1))
	})

	It("refreshes the condition's observedGeneration on a plan change with an unchanged reason", func() {
		c := newCase(noStatusHook)
		startOperator(c.app)
		c.setReady()
		cond := c.expectReason(statusTrue, ReasonInvitationSent)
		Expect(cond.Message).To(HaveSuffix("activation isn't observable, because no applicable ServiceBlueprint declares the adminStatus hook"))
		before := c.cond()

		c.update(func(t *tlmv1alpha1.Tenant) { t.Spec.Plan = tlmv1alpha1.PlanSubscription })
		gen := c.tenant().Generation
		Eventually(func() int64 { return c.cond().ObservedGeneration }, timeout, interval).Should(Equal(gen))
		after := c.cond()
		Expect(after.Reason).To(Equal(before.Reason))
		Expect(after.LastTransitionTime).To(Equal(before.LastTransitionTime))
		Expect(c.onboardingOwner()).To(ConsistOf(FieldOwner))
	})

	It("makes no call while two blueprints declare the same hook, and names both", func() {
		c := newCase(hookConflict)
		startOperator(c.app)
		c.setReady()
		cond := c.expectReason(statusFalse, ReasonOnboardingHookConflict)
		Expect(cond.Message).To(MatchRegexp(`^blueprints (gadget|gizmo)-c\d+ and (gadget|gizmo)-c\d+ both declare the inviteAdmin hook$`))
		Consistently(func() int { return c.app.total() }, 2*time.Second, interval).Should(BeZero())
	})

	It("makes no hook call while the Tenant is being deleted, and drops its metric series once it is gone", func() {
		c := newCase()
		startOperator(c.app)
		c.setReady()
		c.expectProvisioned(true, false)
		Eventually(func() int { return c.app.count(stepAdminStatus) }, timeout, interval).Should(BeNumerically(">", 0), "the poll runs")
		Expect(seriesOf(c.name)).NotTo(BeZero())

		By("deleting it while another finalizer holds it, as the tenant controller's cleanup does")
		c.update(func(t *tlmv1alpha1.Tenant) { t.Finalizers = []string{"example.test/hold"} })
		Expect(k8sClient.Delete(ctx, c.tenant())).To(Succeed())
		time.Sleep(500 * time.Millisecond) // a pass already running may finish its call
		calls, series := c.app.total(), seriesOf(c.name)
		Consistently(func() int { return c.app.total() }, 3*time.Second, interval).Should(Equal(calls))
		Expect(seriesOf(c.name)).To(Equal(series), "the series stay while the Tenant exists")

		By("dropping every series of the Tenant once it is gone")
		c.update(func(t *tlmv1alpha1.Tenant) { t.Finalizers = nil })
		Eventually(func() int { return seriesOf(c.name) }, timeout, interval).Should(BeZero())
		Expect(c.app.total()).To(Equal(calls))
	})
})

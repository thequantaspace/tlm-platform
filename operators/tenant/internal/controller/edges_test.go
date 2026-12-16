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

package controller

import (
	"context"
	"sync"
	"time"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime/schema"
	"k8s.io/apimachinery/pkg/types"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/readiness"
	"github.com/thequantaspace/tlm-platform/operators/tenant/internal/rollup"
)

// refused holds the calls the API server refuses the suite's Reconciler, keyed by callKey.
var refused sync.Map

// callKey names one call: its verb, the object's kind and its namespace/name.
func callKey(verb, kind, ns, name string) string { return verb + " " + kind + " " + ns + "/" + name }

// refuse makes the API server refuse the call with a server timeout until release is called.
func refuse(verb, kind, ns, name string) (release func()) {
	key := callKey(verb, kind, ns, name)
	refused.Store(key, apierrors.NewServerTimeout(schema.GroupResource{Resource: kind}, verb, 1))
	release = func() { refused.Delete(key) }
	DeferCleanup(release)
	return release
}

// kindOf is the object's kind: the GVK of an unstructured object, the Go type of a typed one.
func kindOf(obj client.Object) string {
	if _, ok := obj.(*corev1.Secret); ok {
		return "Secret"
	}
	return obj.GetObjectKind().GroupVersionKind().Kind
}

func (c *faultClient) Get(ctx context.Context, key types.NamespacedName, obj client.Object, opts ...client.GetOption) error {
	if err, ok := refused.Load(callKey("get", kindOf(obj), key.Namespace, key.Name)); ok {
		return err.(error)
	}
	return c.Client.Get(ctx, key, obj, opts...)
}

func (c *faultClient) Create(ctx context.Context, obj client.Object, opts ...client.CreateOption) error {
	if err, ok := refused.Load(callKey("create", kindOf(obj), obj.GetNamespace(), obj.GetName())); ok {
		return err.(error)
	}
	return c.Client.Create(ctx, obj, opts...)
}

// writeRelease reports the child Deployed=True with manifest as its release, as the Helm operator would.
func writeRelease(ns, name, manifest string) {
	GinkgoHelper()
	Eventually(func() error {
		u, err := childOf(widgetGVK, ns, name)
		if err != nil {
			return err
		}
		u.Object[keyStatus] = map[string]any{
			keyConditions:     []any{helmCondition(condDeployed, statusTrue)},
			"deployedRelease": map[string]any{keyName: name, "manifest": manifest},
		}
		return k8sClient.Status().Update(ctx, u)
	}, timeout, interval).Should(Succeed())
}

var _ = Describe("Tenant controller edges (milestone 10)", func() {
	var (
		tenant string
		ns     string
	)
	BeforeEach(func() {
		tenant = unique("t")
		ns = tenantNamespace(tenant)
	})

	It("reports an unreadable release manifest, skips a malformed release object, and waits for a StatefulSet not created yet", func() {
		alpha := createBlueprint(unique(bpAlpha))
		createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
		namespaceReady(tenant)
		waitChild(widgetGVK, ns, alpha.Name)

		By("reporting a manifest it can't parse")
		writeRelease(ns, alpha.Name, "---\nkind: [unclosed\n")
		c := expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonManifestUnreadable)
		Expect(c.Message).To(ContainSubstring("cannot parse status.deployedRelease.manifest"))

		By("skipping an object with a malformed apiVersion, and waiting for a StatefulSet that doesn't exist yet")
		writeRelease(ns, alpha.Name, "---\napiVersion: apps/v1/extra\nkind: Deployment\nmetadata:\n  name: odd\n"+
			"---\napiVersion: apps/v1\nkind: StatefulSet\nmetadata:\n  name: "+alpha.Name+"\n")
		c = expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonWorkloadsNotReady)
		Expect(c.Message).To(ContainSubstring("statefulset/" + alpha.Name + " not found"))
		Expect(c.Message).NotTo(ContainSubstring("odd"))

		setStatefulSet(ns, alpha.Name, "rev-1", "rev-1")
		c = expectCond(tenant, svcCond(alpha.Name), metav1.ConditionTrue, readiness.ReasonServiceReady)
		Expect(c.Message).To(HaveSuffix("1 workloads rolled out (2/2 replicas)"))

		By("ignoring a Deployment of the same name outside the tenant namespaces")
		setDeployment("default", alpha.Name, 0)
		Consistently(func() string { return string(condOf(tenant, svcCond(alpha.Name)).Status) }, time.Second, interval).
			Should(Equal(statusTrue))
	})

	It("forgets a recorded child kind the API server no longer serves, skips an entry it can't read, and keeps an object it doesn't control", func() {
		alpha := createBlueprint(unique(bpAlpha))
		createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
		namespaceReady(tenant)
		waitChild(widgetGVK, ns, alpha.Name)

		// A Widget with the Tenant's labels that the Tenant doesn't control, as a copy by hand would make.
		stray := &unstructured.Unstructured{}
		stray.SetGroupVersionKind(widgetGVK)
		stray.SetNamespace(ns)
		stray.SetName(unique("stray"))
		stray.SetLabels(serviceLabels(tenant, stray.GetName()))
		Expect(k8sClient.Create(ctx, stray)).To(Succeed())

		// What an earlier operator left behind: a kind whose CRD is gone since, and an entry it can't parse.
		Eventually(func() error {
			en := getEN(tenant)
			en.Annotations[annotationChildKinds] = "bad/x/y/Thing,example.test/v1/Widget,gone.example.test/v1/Ghost"
			return k8sClient.Update(ctx, en)
		}, timeout, interval).Should(Succeed())
		updateTenant(tenant, func(t *tlmv1alpha1.Tenant) { t.Labels = map[string]string{"restart": "1"} })

		Eventually(func() string { return getEN(tenant).Annotations[annotationChildKinds] }, timeout, interval).
			Should(Equal("example.test/v1/Widget"))
		Expect(childGone(widgetGVK, ns, stray.GetName())).To(BeFalse(), "an object it doesn't control is never pruned")
		Expect(childGone(widgetGVK, ns, alpha.Name)).To(BeFalse())
	})

	It("restores the generated key into a Secret it controls that holds no data", func() {
		bp := createBlueprint(unique("widget"), onlyFor(tenant), generates("signing-key"))
		t := caseTenant(tenant)
		namespaceReady(tenant)
		s := waitSecret(ns, "signing-key")
		expectGenerated(s, t, bp.Name)

		s.Data = nil
		Expect(k8sClient.Update(ctx, s)).To(Succeed())
		touchTenant(tenant)

		Eventually(func(g Gomega) {
			got, err := getSecret(ns, "signing-key")
			g.Expect(err).NotTo(HaveOccurred())
			g.Expect(got.UID).To(Equal(s.UID))
			g.Expect(got.Data).To(HaveLen(1))
			g.Expect(string(got.Data[signingKey])).To(MatchRegexp(generatedValue))
		}, timeout, interval).Should(Succeed())
	})

	It("holds a blueprint back with ApplyFailed while the API server refuses to read its child, and retries with no trigger", func() {
		alpha := createBlueprint(unique(bpAlpha))
		release := refuse("get", widgetGVK.Kind, ns, alpha.Name)
		createTenant(newTenant(tenant, tlmv1alpha1.PlanFree))
		namespaceReady(tenant)

		c := expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, rollup.ReasonApplyFailed)
		Expect(c.Message).To(HavePrefix("reading " + widgetGVK.Kind + " " + ns + "/" + alpha.Name + ": "))
		Expect(childGone(widgetGVK, ns, alpha.Name)).To(BeTrue(), "no child is applied over a read that failed")

		By("creating the child on a retry of the failed pass once the API server answers")
		release()
		waitChild(widgetGVK, ns, alpha.Name)
		expectCond(tenant, svcCond(alpha.Name), metav1.ConditionFalse, readiness.ReasonConditionNotTrue)
	})

	It("holds a blueprint back with ApplyFailed while the API server refuses to create its generated Secret, and retries with no trigger", func() {
		bp := createBlueprint(unique("widget"), onlyFor(tenant), generates("signing-key"))
		release := refuse("create", "Secret", ns, "signing-key")
		t := caseTenant(tenant)
		namespaceReady(tenant)

		c := expectCond(tenant, svcCond(bp.Name), metav1.ConditionFalse, rollup.ReasonApplyFailed)
		Expect(c.Message).To(HavePrefix("creating Secret " + ns + "/signing-key: "))
		Expect(secretGone(ns, "signing-key")).To(BeTrue())
		Expect(childGone(widgetGVK, ns, bp.Name)).To(BeTrue(), "the child waits for its generated Secret")

		By("creating the Secret, then the child, on a retry of the failed pass once the API server answers")
		release()
		expectGenerated(waitSecret(ns, "signing-key"), t, bp.Name)
		waitChild(widgetGVK, ns, bp.Name)
	})
})

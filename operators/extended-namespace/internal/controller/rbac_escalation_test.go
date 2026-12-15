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
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/rest"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// The operator binds the tenant operator to a Secret-granting ClusterRole while holding no Secret
// permission itself. These cases prove the bind grant lets it bind that role and nothing more.
var _ = Describe("RBAC escalation", func() {
	const (
		user        = "ens-operator-under-test"
		secretsRole = wantSecretsRole
		testNS      = "rbac-escalation"
	)
	secretRules := []rbacv1.PolicyRule{{APIGroups: []string{""}, Resources: []string{"secrets"}, Verbs: []string{"get", "create", "patch", "delete"}}}

	asAdmin := func(objs ...client.Object) {
		GinkgoHelper()
		for _, o := range objs {
			Expect(k8sClient.Create(ctx, o)).To(Succeed())
			DeferCleanup(func() { Expect(client.IgnoreNotFound(k8sClient.Delete(ctx, o))).To(Succeed()) })
		}
	}
	bindingTo := func(name, role string) *rbacv1.RoleBinding {
		return &rbacv1.RoleBinding{
			ObjectMeta: metav1.ObjectMeta{Namespace: testNS, Name: name},
			RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: kindClusterRole, Name: role},
			Subjects:   []rbacv1.Subject{{Kind: rbacv1.ServiceAccountKind, Namespace: wantOperatorNS, Name: wantOperatorName}},
		}
	}

	It("lets the operator bind only the tenant secrets role, and read no Secret", func() {
		asAdmin(
			&corev1.Namespace{ObjectMeta: metav1.ObjectMeta{Name: testNS}},
			&rbacv1.ClusterRole{ObjectMeta: metav1.ObjectMeta{Name: secretsRole}, Rules: secretRules},
			&rbacv1.ClusterRole{ObjectMeta: metav1.ObjectMeta{Name: customRole}, Rules: secretRules},
			// The operator's RoleBinding and bind rules, as its RBAC markers grant them.
			&rbacv1.ClusterRole{ObjectMeta: metav1.ObjectMeta{Name: user}, Rules: []rbacv1.PolicyRule{
				{APIGroups: []string{rbacv1.GroupName}, Resources: []string{"rolebindings"}, Verbs: []string{"get", "list", "watch", "create", "patch", "delete"}},
				{APIGroups: []string{rbacv1.GroupName}, Resources: []string{"clusterroles"}, Verbs: []string{"bind"}, ResourceNames: []string{secretsRole}},
			}},
			&rbacv1.ClusterRoleBinding{
				ObjectMeta: metav1.ObjectMeta{Name: user},
				RoleRef:    rbacv1.RoleRef{APIGroup: rbacv1.GroupName, Kind: kindClusterRole, Name: user},
				Subjects:   []rbacv1.Subject{{Kind: rbacv1.UserKind, APIGroup: rbacv1.GroupName, Name: user}},
			},
		)

		impersonated := rest.CopyConfig(cfg)
		impersonated.Impersonate = rest.ImpersonationConfig{UserName: user}
		operator, err := client.New(impersonated, client.Options{Scheme: k8sClient.Scheme()})
		Expect(err).NotTo(HaveOccurred())

		By("binding the tenant secrets role")
		// The authorizer learns new RBAC objects through its informers, so the first try can be early.
		Eventually(func() error { return operator.Create(ctx, bindingTo("allowed", secretsRole)) }, timeout, interval).Should(Succeed())

		By("refusing to bind another role with the same Secret rules")
		err = operator.Create(ctx, bindingTo("escalation", customRole))
		Expect(apierrors.IsForbidden(err)).To(BeTrue(), "%v", err)

		By("refusing to read Secrets")
		err = operator.Get(ctx, types.NamespacedName{Namespace: testNS, Name: "anything"}, &corev1.Secret{})
		Expect(apierrors.IsForbidden(err)).To(BeTrue(), "%v", err)
	})
})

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
	"testing"

	. "github.com/onsi/gomega"

	networkingv1 "k8s.io/api/networking/v1"
	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	"k8s.io/client-go/kubernetes/scheme"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
	"sigs.k8s.io/controller-runtime/pkg/client/interceptor"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

func optionalPolicy(name string, owner *tlmv1alpha1.ExtendedNamespace) *networkingv1.NetworkPolicy {
	np := &networkingv1.NetworkPolicy{ObjectMeta: metav1.ObjectMeta{Namespace: testNamespace, Name: name}}
	if owner != nil {
		np.OwnerReferences = []metav1.OwnerReference{*metav1.NewControllerRef(owner, tlmv1alpha1.GroupVersion.WithKind("ExtendedNamespace"))}
	}
	return np
}

func TestPruneOptionalPolicies(t *testing.T) {
	en := newEN("acme", tlmv1alpha1.PlanFree, svcEcho)
	foreign := newEN("other", tlmv1alpha1.PlanFree)
	access := []tlmv1alpha1.ServicePorts{{Service: svcEcho, Ports: []int32{8443}}}

	cases := map[string]struct {
		mail        []string
		access      []tlmv1alpha1.ServicePorts
		existing    []client.Object
		wantDeletes int
		wantKept    []string
	}{
		"empty lists, nothing exists: no delete call": {},
		"empty lists, both ours: both deleted": {
			existing:    []client.Object{optionalPolicy(policyEgressMail, en), optionalPolicy(policyFromTenantOperator, en)},
			wantDeletes: 2,
		},
		"lists set: ours kept": {
			mail: []string{svcEcho}, access: access,
			existing: []client.Object{optionalPolicy(policyEgressMail, en), optionalPolicy(policyFromTenantOperator, en)},
			wantKept: []string{policyEgressMail, policyFromTenantOperator},
		},
		"only mail empty: only the mail policy deleted": {
			access:      access,
			existing:    []client.Object{optionalPolicy(policyEgressMail, en), optionalPolicy(policyFromTenantOperator, en)},
			wantDeletes: 1,
			wantKept:    []string{policyFromTenantOperator},
		},
		"empty lists, not ours: kept": {
			existing: []client.Object{optionalPolicy(policyEgressMail, foreign), optionalPolicy(policyFromTenantOperator, nil)},
			wantKept: []string{policyEgressMail, policyFromTenantOperator},
		},
	}
	for name, tc := range cases {
		t.Run(name, func(t *testing.T) {
			g := NewWithT(t)
			deletes := 0
			c := fake.NewClientBuilder().WithScheme(scheme.Scheme).WithObjects(tc.existing...).
				WithInterceptorFuncs(interceptor.Funcs{Delete: func(ctx context.Context, c client.WithWatch, obj client.Object, opts ...client.DeleteOption) error {
					deletes++
					return c.Delete(ctx, obj, opts...)
				}}).Build()
			spec := en.DeepCopy()
			spec.Spec.MailEgress, spec.Spec.OperatorAccess = tc.mail, tc.access

			g.Expect((&Reconciler{Client: c}).pruneOptionalPolicies(context.Background(), spec)).To(Succeed())
			g.Expect(deletes).To(Equal(tc.wantDeletes))
			for _, n := range tc.wantKept {
				g.Expect(c.Get(context.Background(), types.NamespacedName{Namespace: testNamespace, Name: n}, &networkingv1.NetworkPolicy{})).To(Succeed())
			}
			if tc.wantDeletes > 0 && len(tc.wantKept) == 0 {
				err := c.Get(context.Background(), types.NamespacedName{Namespace: testNamespace, Name: policyEgressMail}, &networkingv1.NetworkPolicy{})
				g.Expect(apierrors.IsNotFound(err)).To(BeTrue())
			}
		})
	}
}

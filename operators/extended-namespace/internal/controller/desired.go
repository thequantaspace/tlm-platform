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
	"fmt"
	"net/netip"
	"slices"

	corev1 "k8s.io/api/core/v1"
	networkingv1 "k8s.io/api/networking/v1"
	rbacv1 "k8s.io/api/rbac/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/apis/meta/v1/unstructured"
	"k8s.io/apimachinery/pkg/runtime"
	"k8s.io/apimachinery/pkg/util/intstr"
	corev1ac "k8s.io/client-go/applyconfigurations/core/v1"
	metav1ac "k8s.io/client-go/applyconfigurations/meta/v1"
	networkingac "k8s.io/client-go/applyconfigurations/networking/v1"
	rbacac "k8s.io/client-go/applyconfigurations/rbac/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"

	tlmv1alpha1 "github.com/thequantaspace/tlm-platform/api/v1alpha1"
)

// desiredState returns every object the ExtendedNamespace should own, Namespace first.
// api is the API server's addresses; an egress rule with no destination would allow all egress, so it must not be empty.
func desiredState(en *tlmv1alpha1.ExtendedNamespace, api apiServerEndpoints, opts Options) ([]runtime.ApplyConfiguration, error) {
	if len(api) == 0 {
		return nil, errNoAPIServerEndpoints
	}
	sizing, err := sizingFor(en.Spec.Plan)
	if err != nil {
		return nil, err
	}
	b := builder{en: en, ns: tenantNamespace(en.Spec.TenantName), opts: opts}

	out := []runtime.ApplyConfiguration{b.namespace()}
	for _, svc := range en.Spec.Services {
		out = append(out, b.serviceAccount(svc), b.role(svc), b.roleBinding(svc), b.certificate(svc))
	}
	out = append(out, b.tenantOperatorRoleBinding())
	out = append(out, b.networkPolicies(api)...)
	if len(en.Spec.OperatorAccess) > 0 {
		out = append(out, b.tenantOperatorIngress())
	}
	if len(en.Spec.MailEgress) > 0 {
		out = append(out, b.mailEgress())
	}
	out = append(out, b.collectorService(), b.resourceQuota(sizing), b.limitRange(sizing))
	return out, nil
}

type builder struct {
	en   *tlmv1alpha1.ExtendedNamespace
	ns   string
	opts Options
}

func (b builder) labels(extra ...string) map[string]string {
	l := map[string]string{
		labelManagedBy: fieldOwner,
		labelTenant:    b.en.Spec.TenantName,
	}
	for i := 0; i+1 < len(extra); i += 2 {
		l[extra[i]] = extra[i+1]
	}
	return l
}

func (b builder) serviceLabels(svc string) map[string]string {
	return b.labels(labelService, svc)
}

func (b builder) ownerRef() *metav1ac.OwnerReferenceApplyConfiguration {
	return metav1ac.OwnerReference().
		WithAPIVersion(tlmv1alpha1.GroupVersion.String()).
		WithKind("ExtendedNamespace").
		WithName(b.en.Name).
		WithUID(b.en.UID).
		WithController(true).
		WithBlockOwnerDeletion(true)
}

func (b builder) namespace() *corev1ac.NamespaceApplyConfiguration {
	return corev1ac.Namespace(b.ns).
		WithLabels(b.labels(
			labelPlan, string(b.en.Spec.Plan),
			labelPSAEnforce, psaLevel,
			labelPSAEnforceVersion, psaVersion,
		)).
		WithOwnerReferences(b.ownerRef())
}

func (b builder) serviceAccount(svc string) *corev1ac.ServiceAccountApplyConfiguration {
	return corev1ac.ServiceAccount(svc, b.ns).
		WithLabels(b.serviceLabels(svc)).
		WithOwnerReferences(b.ownerRef())
}

// role builds the service account's Role. It has no rules: the service needs no Kubernetes API access.
func (b builder) role(svc string) *rbacac.RoleApplyConfiguration {
	return rbacac.Role(svc, b.ns).
		WithLabels(b.serviceLabels(svc)).
		WithOwnerReferences(b.ownerRef())
}

func (b builder) roleBinding(svc string) *rbacac.RoleBindingApplyConfiguration {
	return rbacac.RoleBinding(svc, b.ns).
		WithLabels(b.serviceLabels(svc)).
		WithOwnerReferences(b.ownerRef()).
		WithRoleRef(rbacac.RoleRef().WithAPIGroup("rbac.authorization.k8s.io").WithKind("Role").WithName(svc)).
		WithSubjects(rbacac.Subject().WithKind("ServiceAccount").WithName(svc).WithNamespace(b.ns))
}

// tenantOperatorRoleBinding has no service label, so prune never selects it.
func (b builder) tenantOperatorRoleBinding() *rbacac.RoleBindingApplyConfiguration {
	sa := b.opts.TenantOperatorSubject
	return rbacac.RoleBinding(tenantOperatorBinding, b.ns).
		WithLabels(b.labels()).
		WithOwnerReferences(b.ownerRef()).
		WithRoleRef(rbacac.RoleRef().WithAPIGroup(rbacv1.GroupName).WithKind("ClusterRole").WithName(b.opts.TenantOperatorSecretsRole)).
		WithSubjects(rbacac.Subject().WithKind(rbacv1.ServiceAccountKind).WithName(sa.Name).WithNamespace(sa.Namespace))
}

func (b builder) certificate(svc string) runtime.ApplyConfiguration {
	labels := make(map[string]any)
	for k, v := range b.serviceLabels(svc) {
		labels[k] = v
	}
	obj := &unstructured.Unstructured{Object: map[string]any{
		"apiVersion": certificateGVK.GroupVersion().String(),
		keyKind:      certificateGVK.Kind,
		"metadata": map[string]any{
			keyName:     svc,
			"namespace": b.ns,
			"labels":    labels,
			"ownerReferences": []any{map[string]any{
				"apiVersion":         tlmv1alpha1.GroupVersion.String(),
				keyKind:              "ExtendedNamespace",
				keyName:              b.en.Name,
				"uid":                string(b.en.UID),
				"controller":         true,
				"blockOwnerDeletion": true,
			}},
		},
		"spec": map[string]any{
			"secretName": svc + "-tls",
			"dnsNames": []any{
				svc,
				fmt.Sprintf("%s.%s.svc", svc, b.ns),
				fmt.Sprintf("%s.%s.svc.cluster.local", svc, b.ns),
			},
			"duration":    certDuration,
			"renewBefore": certRenewBefore,
			"usages":      []any{"digital signature", "server auth", "client auth"},
			"privateKey": map[string]any{
				"algorithm":      "ECDSA",
				"size":           int64(256),
				"rotationPolicy": "Always",
			},
			"secretTemplate": map[string]any{"labels": labels},
			"issuerRef": map[string]any{
				"group": "cert-manager.io",
				keyKind: "ClusterIssuer",
				keyName: issuerName,
			},
		},
	}}
	return client.ApplyConfigurationFromUnstructured(obj)
}

func (b builder) networkPolicy(name string, types ...networkingv1.PolicyType) *networkingac.NetworkPolicyApplyConfiguration {
	return networkingac.NetworkPolicy(name, b.ns).
		WithLabels(b.labels()).
		WithOwnerReferences(b.ownerRef()).
		WithSpec(networkingac.NetworkPolicySpec().
			WithPodSelector(metav1ac.LabelSelector()).
			WithPolicyTypes(types...))
}

func podsIn(namespace string, podLabels map[string]string) *networkingac.NetworkPolicyPeerApplyConfiguration {
	return networkingac.NetworkPolicyPeer().
		WithNamespaceSelector(metav1ac.LabelSelector().WithMatchLabels(map[string]string{labelNamespaceName: namespace})).
		WithPodSelector(metav1ac.LabelSelector().WithMatchLabels(podLabels))
}

func port(protocol corev1.Protocol, number int) *networkingac.NetworkPolicyPortApplyConfiguration {
	return networkingac.NetworkPolicyPort().WithProtocol(protocol).WithPort(intstr.FromInt32(int32(number))) //nolint:gosec // constants
}

// cnpgPods selects the pods CloudNativePG labels with their cluster name.
func cnpgPods() *metav1ac.LabelSelectorApplyConfiguration {
	return metav1ac.LabelSelector().WithMatchExpressions(
		metav1ac.LabelSelectorRequirement().WithKey(labelCNPGCluster).WithOperator(metav1.LabelSelectorOpExists))
}

func (b builder) networkPolicies(api apiServerEndpoints) []runtime.ApplyConfiguration {
	both := []networkingv1.PolicyType{networkingv1.PolicyTypeIngress, networkingv1.PolicyTypeEgress}
	ingress := []networkingv1.PolicyType{networkingv1.PolicyTypeIngress}
	egress := []networkingv1.PolicyType{networkingv1.PolicyTypeEgress}

	sameNS := networkingac.NetworkPolicyPeer().WithPodSelector(metav1ac.LabelSelector())

	allowSame := b.networkPolicy("allow-same-namespace", both...)
	allowSame.Spec.WithIngress(networkingac.NetworkPolicyIngressRule().WithFrom(sameNS))
	allowSame.Spec.WithEgress(networkingac.NetworkPolicyEgressRule().WithTo(sameNS))

	envoy := b.networkPolicy("allow-from-envoy-gateway", ingress...)
	envoy.Spec.WithIngress(networkingac.NetworkPolicyIngressRule().WithFrom(podsIn(envoyNamespace, map[string]string{
		labelAppName:                  "envoy",
		"app.kubernetes.io/component": "proxy",
	})))

	prometheus := b.networkPolicy("allow-from-prometheus", ingress...)
	prometheus.Spec.WithIngress(networkingac.NetworkPolicyIngressRule().WithFrom(podsIn(observabilityNS, map[string]string{
		labelAppName: "prometheus",
	})))

	otel := b.networkPolicy("allow-egress-otel-collector", egress...)
	otel.Spec.WithEgress(networkingac.NetworkPolicyEgressRule().
		WithTo(podsIn(observabilityNS, map[string]string{
			labelAppName:                 "opentelemetry-collector",
			"app.kubernetes.io/instance": "otel-collector",
		})).
		WithPorts(port(corev1.ProtocolTCP, otlpGRPCPort), port(corev1.ProtocolTCP, otlpHTTPPort)))

	dns := b.networkPolicy("allow-egress-dns", egress...)
	dns.Spec.WithEgress(networkingac.NetworkPolicyEgressRule().
		WithTo(podsIn(kubeSystemNamespace, map[string]string{"k8s-app": "kube-dns"})).
		WithPorts(port(corev1.ProtocolUDP, dnsPort), port(corev1.ProtocolTCP, dnsPort)))

	cnpgIngress := b.networkPolicy("allow-from-cnpg-operator", ingress...)
	cnpgIngress.Spec.WithPodSelector(cnpgPods())
	cnpgIngress.Spec.WithIngress(networkingac.NetworkPolicyIngressRule().
		WithFrom(podsIn(cnpgNamespace, map[string]string{labelAppName: cnpgOperatorName})).
		WithPorts(port(corev1.ProtocolTCP, cnpgStatusPort), port(corev1.ProtocolTCP, postgresPort)))

	cnpgEgress := b.networkPolicy("allow-egress-kube-apiserver-cnpg", egress...)
	cnpgEgress.Spec.WithPodSelector(cnpgPods())
	for _, ep := range api {
		cnpgEgress.Spec.WithEgress(networkingac.NetworkPolicyEgressRule().
			WithTo(networkingac.NetworkPolicyPeer().WithIPBlock(networkingac.IPBlock().WithCIDR(netip.PrefixFrom(ep.Addr(), ep.Addr().BitLen()).String()))).
			WithPorts(port(corev1.ProtocolTCP, int(ep.Port()))))
	}

	return []runtime.ApplyConfiguration{
		b.networkPolicy("default-deny", both...),
		allowSame, envoy, prometheus, otel, dns, cnpgIngress, cnpgEgress,
	}
}

// servicePods selects the pods of the given services by the TLM service label, in sorted order.
func servicePods(services []string) *metav1ac.LabelSelectorApplyConfiguration {
	values := slices.Sorted(slices.Values(services))
	return metav1ac.LabelSelector().WithMatchExpressions(metav1ac.LabelSelectorRequirement().
		WithKey(labelService).WithOperator(metav1.LabelSelectorOpIn).WithValues(slices.Compact(values)...))
}

func (b builder) tenantOperatorIngress() *networkingac.NetworkPolicyApplyConfiguration {
	services := make([]string, 0, len(b.en.Spec.OperatorAccess))
	var ports []int32
	for _, a := range b.en.Spec.OperatorAccess {
		services = append(services, a.Service)
		ports = append(ports, a.Ports...)
	}
	slices.Sort(ports)
	rule := networkingac.NetworkPolicyIngressRule().WithFrom(podsIn(b.opts.TenantOperatorNamespace, map[string]string{
		b.opts.TenantOperatorPodLabel.Key: b.opts.TenantOperatorPodLabel.Value,
	}))
	for _, p := range slices.Compact(ports) {
		rule.WithPorts(networkingac.NetworkPolicyPort().WithProtocol(corev1.ProtocolTCP).WithPort(intstr.FromInt32(p)))
	}

	np := b.networkPolicy(policyFromTenantOperator, networkingv1.PolicyTypeIngress)
	np.Spec.WithPodSelector(servicePods(services)).WithIngress(rule)
	return np
}

func (b builder) mailEgress() *networkingac.NetworkPolicyApplyConfiguration {
	np := b.networkPolicy(policyEgressMail, networkingv1.PolicyTypeEgress)
	np.Spec.WithPodSelector(servicePods(b.en.Spec.MailEgress)).WithEgress(networkingac.NetworkPolicyEgressRule().
		WithTo(podsIn(mailNamespace, map[string]string{labelAppName: mailPodName})).
		WithPorts(port(corev1.ProtocolTCP, smtpPort)))
	return np
}

func (b builder) collectorService() *corev1ac.ServiceApplyConfiguration {
	return corev1ac.Service(collectorName, b.ns).
		WithLabels(b.labels()).
		WithOwnerReferences(b.ownerRef()).
		WithSpec(corev1ac.ServiceSpec().
			WithType(corev1.ServiceTypeExternalName).
			WithExternalName(collectorExternalDNS).
			WithPorts(
				corev1ac.ServicePort().WithName("otlp").WithPort(otlpGRPCPort).WithProtocol(corev1.ProtocolTCP),
				corev1ac.ServicePort().WithName("otlp-http").WithPort(otlpHTTPPort).WithProtocol(corev1.ProtocolTCP),
			))
}

// resourceQuota and limitRange copy the plan's lists: the apply configuration holds the map itself,
// and Apply decodes the server's response into it, which would write into planTable.
func (b builder) resourceQuota(s planSizing) *corev1ac.ResourceQuotaApplyConfiguration {
	return corev1ac.ResourceQuota(quotaName, b.ns).
		WithLabels(b.labels()).
		WithOwnerReferences(b.ownerRef()).
		WithSpec(corev1ac.ResourceQuotaSpec().WithHard(s.quota.DeepCopy()))
}

func (b builder) limitRange(s planSizing) *corev1ac.LimitRangeApplyConfiguration {
	return corev1ac.LimitRange(limitRangeName, b.ns).
		WithLabels(b.labels()).
		WithOwnerReferences(b.ownerRef()).
		WithSpec(corev1ac.LimitRangeSpec().WithLimits(corev1ac.LimitRangeItem().
			WithType(corev1.LimitTypeContainer).
			WithDefaultRequest(s.defaultRequest.DeepCopy()).
			WithDefault(s.defaultLimit.DeepCopy()).
			WithMax(s.max.DeepCopy())))
}

// serviceSet returns the service names as a set.
func serviceSet(services []string) map[string]struct{} {
	set := make(map[string]struct{}, len(services))
	for _, s := range services {
		set[s] = struct{}{}
	}
	return set
}

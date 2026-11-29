import 'package:fera_contracts/fera_contracts.dart';

/// Nome do status da solicitação como o vendedor e o comprador leem na tela.
/// Fica num arquivo só para a lista, os detalhes e a precificação mostrarem
/// sempre o mesmo texto.
String requestStatusLabel(RequestStatus status) => switch (status) {
  RequestStatus.received => 'A precificar',
  RequestStatus.needsInformation => 'Aguardando informações',
  RequestStatus.drafting => 'Em elaboração',
  RequestStatus.quoted => 'Proposta enviada',
  RequestStatus.closed => 'Encerrada',
  RequestStatus.pending => 'Aguardando aprovação',
  RequestStatus.approved => 'Aprovado',
  RequestStatus.rejected => 'Recusado',
  RequestStatus.inProduction => 'Em produção',
  RequestStatus.completed => 'Concluído',
  RequestStatus.cancelled => 'Cancelado',
};

import { Ionicons } from '@expo/vector-icons';
import { useFocusEffect, useLocalSearchParams } from 'expo-router';
import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { Pressable, View } from 'react-native';
import { useAuth } from '../../src/auth';
import { MESES, diaSemana, ocurrencias, sumarDias } from '../../src/calendario';
import * as repo from '../../src/data/repo';
import { Text } from '../../src/texto';
import { useTema } from '../../src/theme';
import type { ArqueroLista, Evento } from '../../src/types';
import { Campo, Cargando, Chip, Pantalla, Titulo, Txt, Vacio } from '../../src/ui';
import { avisar, confirmar, hoyISO } from '../../src/util';
import { conModulo } from '../../src/ModuloApagado';

const DIAS_LARGOS = ['Domingo', 'Lunes', 'Martes', 'Miércoles', 'Jueves', 'Viernes', 'Sábado'];
const tituloDia = (iso: string) => `${DIAS_LARGOS[diaSemana(iso)]} ${Number(iso.slice(8, 10))} de ${MESES[Number(iso.slice(5, 7)) - 1]}`;
const VERDE = '#2E9E5B';

/** Reservas de una clase (admins y entrenadores/as): quiénes tienen lugar, la lista de espera, sacar o anotar a alguien. */
function Reservas() {
  const { t } = useTema();
  const { club, esAdmin, usuario } = useAuth();
  const params = useLocalSearchParams<{ id: string; dia?: string }>();
  const hoy = hoyISO();
  const [ev, setEv] = useState<Evento | null | undefined>(undefined);
  const [lista, setLista] = useState<ArqueroLista[]>([]);
  const [dia, setDia] = useState(params.dia ?? hoy);
  const [fila, setFila] = useState<string[] | null>(null);
  const [cambiando, setCambiando] = useState<string | null>(null);
  const [q, setQ] = useState('');

  useFocusEffect(useCallback(() => {
    if (!club) return;
    Promise.all([repo.listarEventos(club.id), repo.listaAsistencia(club.id)])
      .then(([es, l]) => { setEv(es.find((e) => e.id === params.id) ?? null); setLista(l); })
      .catch(() => setEv(null));
  }, [club, params.id]));

  // Días con clase: del último mes a los próximos 4 meses, para pasar de una a otra.
  const dias = useMemo(() => (ev ? ocurrencias([ev], [], sumarDias(hoy, -31), sumarDias(hoy, 120)).map((o) => o.dia) : []), [ev, hoy]);
  const diaOk = dias.includes(dia) ? dia : dias.find((d) => d >= hoy) ?? dias[dias.length - 1];

  const cargarFila = useCallback(() => {
    if (!ev || !diaOk) return;
    setFila(null);
    repo.listarReservas(ev, diaOk).then((r) => setFila(r.map((x) => x.arqueroId))).catch(() => setFila([]));
  }, [ev, diaOk]);
  useEffect(cargarFila, [cargarFila]);

  if (!repo.tomaLista(usuario, esAdmin)) return <Pantalla><Vacio texto="Solo admins y entrenadores/as ven las reservas." /></Pantalla>;
  if (ev === undefined) return <Cargando />;
  if (!ev || !ev.reserva) return <Pantalla><Vacio texto="Esta clase no existe o no tiene reserva de lugar." /></Pantalla>;
  if (!diaOk) return <Pantalla><Titulo>{ev.titulo}</Titulo><Vacio texto="No hay clases en estas fechas." /></Pantalla>;

  const cupo = ev.cupo ?? 0;
  const i = dias.indexOf(diaOk);
  const porId = new Map(lista.map((a) => [a.id, a]));
  const nombre = (id: string) => { const a = porId.get(id); return a ? `${a.apellido}, ${a.nombre}` : 'Socio'; };
  const conLugar = (fila ?? []).slice(0, cupo);
  const espera = (fila ?? []).slice(cupo);
  const texto = q.trim().toLowerCase();
  const sinReserva = lista.filter((a) => !(fila ?? []).includes(a.id) && (!texto || `${a.nombre} ${a.apellido} ${a.alias}`.toLowerCase().includes(texto)));

  const cambiar = async (id: string, si: boolean) => {
    if (!si && !(await confirmar('Sacar reserva', `¿Sacar a ${nombre(id)} de esta clase?${espera.length && conLugar.includes(id) ? ' Sube el primero de la espera y le avisamos.' : ''}`, 'Sacar'))) return;
    setCambiando(id);
    try {
      await repo.reservarLugar(ev, diaOk, id, si);
      cargarFila();
    } catch (e) {
      await avisar('No se pudo', (e as Error).message);
    } finally {
      setCambiando(null);
    }
  };

  const Fila = ({ id, n, enEspera }: { id: string; n: number; enEspera?: boolean }) => (
    <View style={{ flexDirection: 'row', alignItems: 'center', gap: 10, padding: 12, borderRadius: 12, borderWidth: 1, borderColor: t.border, backgroundColor: t.surface }}>
      <Text style={{ width: 26, color: enEspera ? t.muted : VERDE, fontWeight: '800' }}>{n}</Text>
      <Text style={{ flex: 1, color: t.text, fontWeight: '700' }}>{nombre(id)}</Text>
      {porId.get(id)?.menor ? <Chip texto="Menor" /> : null}
      <Pressable accessibilityRole="button" accessibilityLabel={`Sacar a ${nombre(id)}`} disabled={cambiando === id} onPress={() => cambiar(id, false)} hitSlop={8} style={{ opacity: cambiando === id ? 0.4 : 1 }}>
        <Ionicons name="close-circle-outline" size={24} color={t.muted} />
      </Pressable>
    </View>
  );

  return (
    <Pantalla>
      <Titulo>{ev.titulo}</Titulo>
      <View style={{ flexDirection: 'row', alignItems: 'center', gap: 6 }}>
        <Pressable accessibilityRole="button" accessibilityLabel="Clase anterior" disabled={i <= 0} onPress={() => setDia(dias[i - 1])} hitSlop={8} style={{ padding: 6, opacity: i <= 0 ? 0.3 : 1 }}>
          <Ionicons name="chevron-back" size={22} color={t.text} />
        </Pressable>
        <Text style={{ flex: 1, textAlign: 'center', color: t.text, fontWeight: '800', fontSize: 17 }}>
          {diaOk === hoy ? `Hoy · ${tituloDia(diaOk)}` : tituloDia(diaOk)}{ev.horaInicio ? ` · ${ev.horaInicio}` : ''}
        </Text>
        <Pressable accessibilityRole="button" accessibilityLabel="Clase siguiente" disabled={i >= dias.length - 1} onPress={() => setDia(dias[i + 1])} hitSlop={8} style={{ padding: 6, opacity: i >= dias.length - 1 ? 0.3 : 1 }}>
          <Ionicons name="chevron-forward" size={22} color={t.text} />
        </Pressable>
      </View>

      {fila === null ? <Cargando /> : (
        <>
          <Txt muted style={{ textAlign: 'center' }}>
            {conLugar.length} de {cupo} lugares{espera.length ? ` · ${espera.length} en espera` : ''}
          </Txt>

          <Titulo style={{ fontSize: 18 }}>Tienen lugar</Titulo>
          {conLugar.length ? <View style={{ gap: 8 }}>{conLugar.map((id, k) => <Fila key={id} id={id} n={k + 1} />)}</View> : <Vacio texto="Nadie reservó todavía." />}

          {espera.length ? (
            <>
              <Titulo style={{ fontSize: 18 }}>Lista de espera</Titulo>
              <Txt muted style={{ marginTop: -6 }}>Si alguien cancela, sube el primero y le llega un aviso.</Txt>
              <View style={{ gap: 8 }}>{espera.map((id, k) => <Fila key={id} id={id} n={k + 1} enEspera />)}</View>
            </>
          ) : null}

          <Titulo style={{ fontSize: 18 }}>Anotar a alguien</Titulo>
          {lista.length > 10 ? <Campo label="Buscar" value={q} onChangeText={setQ} placeholder="Nombre o apellido" /> : null}
          <View style={{ gap: 8 }}>
            {sinReserva.map((a) => (
              <Pressable key={a.id} accessibilityRole="button" disabled={cambiando === a.id} onPress={() => cambiar(a.id, true)}
                style={{ flexDirection: 'row', alignItems: 'center', gap: 10, padding: 12, borderRadius: 12, borderWidth: 1, borderColor: t.border, backgroundColor: t.surface, opacity: cambiando === a.id ? 0.6 : 1 }}>
                <Ionicons name="add-circle-outline" size={24} color={t.accent} />
                <Text style={{ flex: 1, color: t.text, fontWeight: '700' }}>{a.apellido}, {a.nombre}</Text>
                <Text style={{ color: t.accent, fontWeight: '700', fontSize: 13 }}>{conLugar.length < cupo ? 'Anotar' : 'A la espera'}</Text>
              </Pressable>
            ))}
            {!sinReserva.length ? <Txt muted>{texto ? 'No hay arqueros con ese nombre sin reserva.' : 'Todos los arqueros ya reservaron.'}</Txt> : null}
          </View>
        </>
      )}
    </Pantalla>
  );
}

export default conModulo('asistencia', Reservas);
